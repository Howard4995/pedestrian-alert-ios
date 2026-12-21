import CoreGraphics
import Foundation

/// 地面幾何距離：偵測器只給框，距離 = 手機高度 + 傾角 + 框底邊位置 + 視野角。
///
/// 原則（網頁版驗證過的）：
/// - 焦距單一來源：以「長邊視野角」為設定值，依串流尺寸換算有效 vfov/hfov，
///   距離、橫向位置、盲區、最遠可見、BEV 全部同源，禁止各算各的。
/// - 高度由使用者輸入並實測固定（不參與擬合）；bias（傾角零偏）與視野角
///   用捲尺 1/3/5m 擬合、未參與擬合的 holdout 距離驗證後才可宣稱校準完成
///   （契約見 GeometryCalibration，未驗證一律降級、不可宣稱）。
/// - 未校準誤差約 ±15%（2–3m）、5m 外 >25%：顯示一律區間，>6m 只顯示
///   「6公尺以上」；等級/走廊判定應以 uncertainty() 放大，不可只用點值。
/// - 座標系：forward/lat 是「相機座標系」——forward 沿光軸在地面的投影、
///   lat 與之垂直（左負右正），不是行走方向座標系。yaw（光軸水平偏離
///   行走方向）未量測：yaw 誤差 10° 時 3m 處 lat 偏移約 0.53m
///   （= 3·tan10°），走廊/車道判定必須以 latShiftFromYawM /
///   uncertainty(maxYawErrorDeg:) 吸收，或以 cameraToWalking 換算。
/// - tiltBias 一致套用：所有吃 tiltDeg 的公開 API（groundPoint / distance /
///   expectedGroundZ / depthZToHorizontalFactor / lateralFactor /
///   visibleLatRangeM / blindZoneM / minVBottom 新舊 / tiltGate）都把
///   config 的有效 bias 加到傳入的 raw tilt 上，呼叫端只傳感測器原值、
///   不可預先加 bias（會雙重套用）。maxTiltDeg 回傳的是 raw tilt 上限
///   （已扣 bias）。無 tilt 輸入的 API（visibleHalfWidthM / displayRange /
///   lateral 退回近似）不涉及 bias，文件各有註明。
/// - imgsz 偵測 640／深度 768：正規化座標與 FOV/距離換算式不因
///   imgsz 改變（letterbox validRect 反解同式），但偵測框底
///   量化/小物可見性與深度取樣解析度改變，框底分布與深度
///   尺度可能位移——須對 640 偵測＋深度重做捲尺校準（幾何
///   擬合＋holdout、深度尺度），不可沿用 416 時代結論。深度
///   校準證據綁模型內容 identity（DepthEstimator），768 重轉
///   後 identity 變更，舊深度校準自動失效；幾何校準紀錄不
///   綁模型 identity，不會自動失效，須人工重校後才可宣稱。
/// - fail-closed：NaN/inf、u/v 出畫面、傾角出接受域、設定/串流尺寸無效、
///   FOV 未知時，Optional API 一律回 nil，不回夾值/預設值冒充量測。
///   非 Optional 的舊 API（lateral / visibleHalfWidthM / maxTiltDeg /
///   舊 minVBottom）僅為相容保留，各自文件標明假值風險，整合時應改用
///   對應的 Optional 版本。

/// FOV 知識狀態：設定值與鏡頭實際值的關係。API 不假裝相符——
/// unknown/mismatched 時 visibleLatRangeM 回 nil（車道兩側皆堵、
/// 只給 stop），unknown 時所有射線 API 回 nil。
enum FOVKnowledge: Equatable {
    /// 硬體回報（activeFormat.videoFieldOfView）已知，且焦距
    /// 實際以硬體值計算（見 effectiveLongEdgeFovDeg）——與
    /// 設定值差多少不再重要，設定值根本不進計算。
    case hardwareVerified
    /// 捲尺校準擬合出的 FOV 且 holdout 驗證通過（見 GeometryCalibration）。
    /// 未附驗證校準時 config 寫 .calibrated 會被 effectiveFOVKnowledge
    /// 降回 .assumed，不可只改枚舉宣稱。
    case calibrated
    /// 只是設定/預設值（如 60°），未經硬體核對也未校準。幾何可算，
    /// 但恆降級、不可支撐 clear，不確定性另加寬。
    case assumed
    /// 完全不知道 FOV（無設定、無硬體回報）：射線不可評估，回 nil。
    case unknown
    /// 舊式宣稱：只知道硬體值與設定不符。payload 本身就是
    /// 硬體值，effectiveLongEdgeFovDeg 會直接拿它算焦距、
    /// effectiveFOVKnowledge 升為 .hardwareVerified；僅當
    /// payload 無效時才停在此狀態（isValid=false，fail-closed）。
    case mismatched(hardwareLongEdgeFovDeg: Double)
}

/// 捲尺校準紀錄與宣稱契約（第5輪）：
/// - 擬合：高度實測固定不擬合；以捲尺 1/3/5m（或等效多距離）擬合
///   tiltBiasDeg 與 longEdgeFovDeg（vfov/hfov 由長邊 FOV＋串流尺寸
///   換算，校準當下的 vfov 不是獨立參數、不可另存一份各算各的）。
/// - holdout：至少一個未參與擬合的距離（如 2m）實測，
///   holdoutMaxRelativeError = holdout 各點 |估計−捲尺|/捲尺 的最大值，
///   holdoutSampleCount = holdout 點數。兩者缺一、誤差 >15% 或
///   參數越界，isVerified = false，GeometryConfig 不可宣稱校準、
///   degradedReason 非 nil（fail-closed）。
/// - 校準後改 phoneHeightM（與紀錄差 >2cm）即失效。effective
///   bias/FOV 只採用 isVerified 且高度未改（≤2cm）的紀錄
///   （GeometryConfig.usableCalibration）；未驗證、高度已改或
///   欄位損壞的紀錄一律忽略、退回設定值（FOV 仍硬體優先），
///   不可讓未驗證紀錄悄悄進焦距/bias 計算、也不因紀錄損壞
///   整份設定失效——忽略後以未校準降級呈現。
/// - 換手機/鏡頭/串流格式（長邊 FOV 改變）必須重校，舊紀錄不可沿用。
struct GeometryCalibration {
    var tiltBiasDeg: Double
    var longEdgeFovDeg: Double
    var phoneHeightM: Double
    var holdoutMaxRelativeError: Double? = nil
    var holdoutSampleCount: Int = 0

    /// holdout 誤差宣稱上限：超過未校準的 ±15% 水準不算校準完成。
    static let maxHoldoutRelativeError: Double = 0.15

    var isVerified: Bool {
        guard tiltBiasDeg.isFinite, (-10...10).contains(tiltBiasDeg),
              longEdgeFovDeg.isFinite, (30...100).contains(longEdgeFovDeg),
              phoneHeightM.isFinite, (0.6...1.6).contains(phoneHeightM),
              holdoutSampleCount >= 1,
              let holdout = holdoutMaxRelativeError,
              holdout.isFinite,
              (0...Self.maxHoldoutRelativeError).contains(holdout)
        else { return false }
        return true
    }
}

struct GeometryConfig {
    // 預設與 WarningEngine 設定預設一致（1.10），避免兩處各寫一份
    // 預設值、快照漏傳時距離悄悄換基準（第2輪A P1-18）。
    var phoneHeightM: Double = 1.10        // 使用者輸入，實測固定
    var longEdgeFovDeg: Double = 60        // 長邊視野角（設定值，校準後更新）
    var tiltBiasDeg: Double = 0            // 傾角零偏（校準擬合）
    /// 是否完成捲尺擬合＋holdout 驗證（預設否）。單獨把此旗標設 true
    /// 不再構成宣稱：必須同時附 calibration 且 isVerified、高度未改，
    /// 否則 isCalibrationVerified = false、degradedReason 非 nil
    /// （第5輪：舊版旗標可無證據宣稱、bias 又無呼叫端傳入是死碼）。
    var calibrated: Bool = false
    /// 校準紀錄（bias＋長邊 FOV＋holdout 誤差）。僅
    /// usableCalibration（isVerified 且高度未改）才是 bias
    /// 權威來源、FOV 在無硬體回報時的依據（硬體優先）；
    /// 其餘紀錄視同不存在（見 usableCalibration）。
    var calibration: GeometryCalibration? = nil
    /// FOV 知識狀態，預設 .assumed（設定值未核對）。呼叫端整合：
    /// 硬體回報已知傳 hardwareLongEdgeFovDeg（計算直接用它、
    /// 標 verified，與設定差多少無關）；無回報維持 .assumed
    /// （設定值 fallback 未驗證，降級但可算）；.unknown 僅用於
    /// 真的沒有任何 FOV 依據時。
    var fovKnowledge: FOVKnowledge = .assumed
    /// 鏡頭硬體長邊 FOV（CameraSession verified 回報）。已知時
    /// 焦距一律以此計算，設定值 longEdgeFovDeg 僅作無硬體
    /// 回報時的 fallback（.assumed，未驗證、降級＋不確定性
    /// 加寬）。舊版硬體值只拿來比對標籤、計算仍用設定 60°，
    /// 差 5° 還標 hardwareVerified——標籤與計算脫鉤（P0）。
    var hardwareLongEdgeFovDeg: Double? = nil

    /// 可進計算的校準紀錄：isVerified（holdout 通過、參數
    /// 有界）且現行 phoneHeightM 與紀錄差 ≤2cm 才成立。
    /// 未驗證、高度已改、欄位 NaN/越界的紀錄回 nil——
    /// effective bias/FOV、fovMismatchDeg、降級判定一律
    /// 忽略它，退回設定值＋未校準降級（fail-closed 宣稱、
    /// 不讓未驗證參數進計算）。calibrated 旗標只管宣稱
    /// （isCalibrationVerified），不決定紀錄是否可進計算：
    /// 已驗證紀錄可用於計算，但旗標未開時仍降級呈現。
    var usableCalibration: GeometryCalibration? {
        guard let calibration, calibration.isVerified,
              phoneHeightM.isFinite,
              // +1e-9：1.12−1.10 在 Double 略大於 0.02，
              // 恰改 2cm 不應因浮點表示被判失效。
              abs(phoneHeightM - calibration.phoneHeightM)
                  <= 0.02 + 1e-9
        else { return nil }
        return calibration
    }

    /// 有效 bias 單一來源：usableCalibration 優先，否則設定值。
    /// 未驗證/高度已改的紀錄 bias 不進計算。
    var effectiveTiltBiasDeg: Double {
        usableCalibration?.tiltBiasDeg ?? tiltBiasDeg
    }
    /// 有效 FOV 單一來源：硬體值（欄位或 .mismatched payload）
    /// 優先，其次 usableCalibration，最後才是未驗證的設定值。
    /// 校準 FOV 與硬體差 > 容忍值（2°）時 degradedReason
    /// 明示需重校（bias 是在舊 FOV 下擬合的，組合未驗證），
    /// 不確定性另加寬（見 relativeDistanceUncertainty）。
    var effectiveLongEdgeFovDeg: Double {
        if let hw = hardwareLongEdgeFovDeg, hw.isFinite,
           (30...100).contains(hw) { return hw }
        if case .mismatched(let hw) = fovKnowledge,
           hw.isFinite, (30...100).contains(hw) { return hw }
        return usableCalibration?.longEdgeFovDeg ?? longEdgeFovDeg
    }
    /// usableCalibration 的 FOV 與硬體 FOV 差（度，絕對值）；
    /// 無可用紀錄或無硬體值回 nil。> fovMismatchToleranceDeg
    /// （2°）即降級：焦距雖以硬體值算，bias 卻是在校準
    /// FOV 下擬合的，兩者組合未經 holdout 驗證。
    var calibrationHardwareFovDiffDeg: Double? {
        guard let cal = usableCalibration, hasHardwareFov
        else { return nil }
        return abs(effectiveLongEdgeFovDeg - cal.longEdgeFovDeg)
    }
    var calibrationFovMismatchesHardware: Bool {
        guard let diff = calibrationHardwareFovDiffDeg
        else { return false }
        return diff > GroundGeometry.fovMismatchToleranceDeg
    }
    /// 是否有可用硬體 FOV 進計算（欄位或 mismatched payload）。
    var hasHardwareFov: Bool {
        if let hw = hardwareLongEdgeFovDeg {
            return hw.isFinite && (30...100).contains(hw)
        }
        if case .mismatched(let hw) = fovKnowledge {
            return hw.isFinite && (30...100).contains(hw)
        }
        return false
    }

    /// 設定驗證（第2輪A P1-17；第5輪改 fail-closed）：NaN/inf/離譜值
    /// （UserDefaults 損壞、bridge 傳入未擋）不可進幾何。舊版 safe*
    /// 把 NaN 夾回預設值繼續算，是假值；現在 isValid = false 時
    /// 所有 Optional 幾何 API 回 nil、degradedReason 明示。
    /// safe* 僅供內部在已驗證後防除零/三角函數定義域，不可單獨
    /// 作為「值可信」的依據。
    var isValid: Bool {
        guard phoneHeightM.isFinite, (0.6...1.6).contains(phoneHeightM),
              effectiveLongEdgeFovDeg.isFinite,
              (30...100).contains(effectiveLongEdgeFovDeg),
              effectiveTiltBiasDeg.isFinite,
              (-10...10).contains(effectiveTiltBiasDeg)
        else { return false }
        // 校準紀錄損壞/未驗證/高度已改不使整份設定失效：
        // usableCalibration 為 nil、紀錄被忽略，effective
        // bias/FOV 退回設定值並以未校準降級（上方已驗證
        // effective 值本身有界）。不可反過來用損壞紀錄的
        // bias/FOV 算距離——effective* 只讀 usableCalibration。
        if case .mismatched(let hw) = fovKnowledge {
            guard hw.isFinite, (30...100).contains(hw) else { return false }
        }
        if let hw = hardwareLongEdgeFovDeg {
            guard hw.isFinite, (30...100).contains(hw) else { return false }
        }
        return true
    }
    var safePhoneHeightM: Double {
        phoneHeightM.isFinite ? min(max(phoneHeightM, 0.6), 1.6) : 1.10
    }
    var safeLongEdgeFovDeg: Double {
        let fov = effectiveLongEdgeFovDeg
        return fov.isFinite ? min(max(fov, 30), 100) : 60
    }
    var safeTiltBiasDeg: Double {
        let bias = effectiveTiltBiasDeg
        return bias.isFinite ? min(max(bias, -10), 10) : 0
    }

    /// 校準宣稱是否成立：旗標＋usableCalibration（isVerified
    /// 且高度未改）＋設定有效。旗標單獨成立不構成宣稱。
    var isCalibrationVerified: Bool {
        calibrated && isValid && usableCalibration != nil
    }

    /// 實際生效的 FOV 知識狀態：explicit 的 unknown/mismatched
    /// 永遠優先（硬體證據推翻舊校準）；驗證校準成立才算 .calibrated；
    /// config 自稱 .calibrated 但無驗證紀錄降回 .assumed。
    var effectiveFOVKnowledge: FOVKnowledge {
        if fovKnowledge == .unknown { return .unknown }
        // 硬體值已知且實際進焦距計算（effectiveLongEdgeFovDeg）
        // 才可宣稱 verified；設定值與硬體差多少都不影響。
        if hasHardwareFov { return .hardwareVerified }
        switch fovKnowledge {
        case .unknown, .mismatched:
            return fovKnowledge
        case .hardwareVerified, .assumed, .calibrated:
            if isCalibrationVerified { return .calibrated }
            // 無硬體值撐腰的 .hardwareVerified 宣稱降回
            // .assumed（未驗證）：標籤不可脫離計算來源。
            return .assumed
        }
    }

    var degradedReason: String? {
        if !isValid { return "地面幾何設定無效，距離不可評估" }
        switch effectiveFOVKnowledge {
        case .unknown:
            return "視野角未知，地面幾何距離不可評估"
        case .mismatched(let hw):
            return "視野角設定與鏡頭規格不符（鏡頭約\(Int(hw.rounded()))°），距離可能偏差，不給閃避方向"
        case .calibrated, .hardwareVerified, .assumed:
            break
        }
        // 校準 FOV 與硬體差 >2° 降級（不論 calibrated 旗標：
        // usableCalibration 的 bias 實際進了計算，組合未驗證
        // 就必須明示；旗標未開時此訊息比「未校準」更具體）。
        if calibrationFovMismatchesHardware {
            return "校準視野角與鏡頭規格不符，需重新捲尺校準，距離僅供參考"
        }
        if !isCalibrationVerified {
            return "地面幾何未捲尺校準（需 holdout 驗證），距離僅供參考"
        }
        return nil
    }
    var isDegraded: Bool { degradedReason != nil }
}

/// 距離/橫向不確定性估計（第5輪）：點值不可直接進等級/走廊判定，
/// 呼叫端以 forwardM/latM 放大區間（或用 latInterval）。
struct GeometryUncertainty {
    /// forward 相對不確定性（0.15 = ±15%）。
    var forwardRelative: Double
    /// forward 絕對不確定性（公尺）= forward × forwardRelative。
    var forwardM: Double
    /// lat 絕對不確定性（公尺）：含 lat 本身比例誤差、半寬比例
    /// 誤差（有傳 halfWidthM 時）與 yaw 偏移。呼叫端若已用
    /// expandedHalfWidthM 放大半寬，傳 halfWidthM: 0 避免重複計。
    var latM: Double
    /// 是否以驗證校準為依據（false = 未校準保守估計）。
    var isCalibrationVerified: Bool
}

/// 傾角閘門狀態（單一真相，第5輪）：接受域與遲滯帶分工明確——
/// 幾何只在 accepted 內可評估；hysteresisHold 只是防橫幅閃爍的
/// 遲滯，幾何 API 仍回 nil，呼叫端必須降級、不可給 clear/方向；
/// paused 一律暫停警告並明示。
enum TiltGate {
    case accepted
    case hysteresisHold
    case paused
}

struct GroundGeometry {
    /// danger 半徑（公尺）：警告門檻與盲區降級共用單一來源。
    /// 盲區一旦大於此值，純幾何距離永遠 ≥ 盲區、永遠進不了 danger，
    /// 必須靠框底裁切下限與降級提示補（見 WarningEngine）。
    static let dangerDistM: Double = 1.2

    // MARK: - 單一真相常數（呼叫端共用，禁止再寫死 50/90/48/92/25/5）
    /// 幾何接受域（有效傾角 = raw + bias）：射線 API 只在此域內回值。
    static let acceptedTiltRangeDeg: ClosedRange<Double> = 50...90
    /// publish 遲滯帶：已在域內時傾角在此帶內不立刻切暫停橫幅，
    /// 但 48–50 / 90–92 幾何仍不可評估（見 TiltGate.hysteresisHold）。
    /// 恢復（wasInRange = false）必須回到接受域，不可在遲滯帶恢復。
    static let tiltHysteresisRangeDeg: ClosedRange<Double> = 48...92
    /// 警告閘門 roll 上限：超過暫停警告（publish 把關）。
    static let maxRollDegForWarning: Double = 25
    /// 射線數學 roll 上限：25–45° 幾何仍可算（供降級文案/盲區提示），
    /// 但警告閘門已暫停，不可拿來給方向/clear。
    static let maxRollDegForRay: Double = 45
    /// 校準 FOV 與硬體 FOV 差容忍值（度）：超過即降級需重校
    /// （bias 在校準 FOV 下擬合、焦距以硬體值算，組合未
    /// 驗證）。2° 約對應焦距 ~3–4% 偏差，再大不可沿用
    /// holdout 誤差宣稱。呼叫端共用此常數，禁止另寫死。
    static let fovMismatchToleranceDeg: Double = 2
    /// 行走走廊總寬 60cm（Howard 2026-12-20 定案）：半寬
    /// 0.3m，物體決策區間進入 ±0.3m 線內才算進走廊提示。
    /// 提示判定共用此單一來源，禁止各處寫死 0.3/0.6。
    /// 盲區/覆蓋閘門另用 coverageHalfWidthM，不連帶放寬。
    static let corridorWidthM: Double = 0.6
    static let corridorHalfWidthM: Double = corridorWidthM / 2
    /// 安全覆蓋半寬（身體寬＋餘裕）：盲區與綠燈橫向覆蓋
    /// 閘門用此值，不隨提示走廊縮窄而放寬——藍帶 60cm
    /// 只決定提示觸發，近距左右 ±0.6m 看不見仍降級擋綠。
    static let coverageHalfWidthM: Double = 0.6
    /// 可評估 forward 上限（公尺）： 超過此值一律 nil，不外推。
    static let maxEvaluableForwardM: Double = 50
    /// 地面射線最小俯角（度，Q5）：groundPoint 與
    /// visibleLatRangeM 共用同一守衛，不放寬。俯角
    /// 小於此值時地面交點對姿態誤差極端敏感，
    /// 距離 d 處地面俯角 atan(h/d) < 8° 即不可評估，
    /// 即 d > h/tan(8°) 一律 nil——低高度時 6m 地面
    /// 本就不可評估，不可以 roll 邊界交線繞過。
    static let minGroundDepressionDeg: Double = 8
    /// 覆蓋驗證平面（公尺）：1.2m 起每 0.6m 抽驗至
    /// 6m，roll 下不假設單調、任一平面失敗即覆蓋
    /// 不完整（Q5 單一真相，publish/PiP/DTO 共用）。
    static let coveragePlanesM: [Double] = [
        1.2, 1.8, 2.4, 3.0, 3.6, 4.2, 4.8, 5.4, 6.0]
    /// 偵測覆蓋宣稱上限（公尺）：綠色/藍帶只宣稱
    /// 到此距離；車路顯示 rangeM=10 永不進此判定。
    static let coverageClaimM: Double = 6.0

    var config: GeometryConfig
    /// 幾何降級原因（nil = 校準驗證成立且 FOV 無異常），供
    /// WarningEngine publish 讀取；深度尺度未校準另見
    /// DepthEstimator.degradedReason / DepthMap.degradedReason，
    /// 兩者任一非 nil 都不可支撐 clear。
    var degradedReason: String? { config.degradedReason }
    var isDegraded: Bool { config.isDegraded }
    /// 串流尺寸（寬幅 1280×720 時 vfov_eff ≈ 36°、hfov = 60°；
    /// 直向 720×1280 時 vfov = 60°、hfov ≈ 36°）
    var streamWidth: Double = 1280
    var streamHeight: Double = 720

    /// 串流尺寸驗證（第5輪 fail-closed）：0/NaN/離譜尺寸不可夾回
    /// 預設繼續算（舊版會把直向誤算成橫向焦距）。無效時射線回 nil。
    var isStreamValid: Bool {
        streamWidth.isFinite && streamHeight.isFinite
            && (16...8192).contains(streamWidth)
            && (16...8192).contains(streamHeight)
    }
    /// 射線是否可評估：設定有效、串流有效、FOV 非 unknown。
    /// mismatched 仍可算距離（降級＋加寬不確定性），但
    /// visibleLatRangeM 另行回 nil。
    var isEvaluable: Bool {
        config.isValid && isStreamValid
            && config.effectiveFOVKnowledge != .unknown
    }
    private var safeStreamWidth: Double {
        streamWidth.isFinite && streamWidth > 0 ? streamWidth : 720
    }
    private var safeStreamHeight: Double {
        streamHeight.isFinite && streamHeight > 0 ? streamHeight : 1280
    }
    /// 焦距（以長邊像素為單位）：f = (longEdge/2) / tan(longEdgeFov/2)
    private var focalPx: Double {
        let longEdge = max(safeStreamWidth, safeStreamHeight)
        return (longEdge / 2) / tan(config.safeLongEdgeFovDeg * .pi / 360)
    }
    /// vfov/hfov（度）。非 Optional 版在設定/串流無效時回夾值換算，
    /// 僅供顯示文案；判定用 vfovDegIfEvaluable / hfovDegIfEvaluable。
    var vfovDeg: Double { 2 * atan((safeStreamHeight / 2) / focalPx) * 180 / .pi }
    var hfovDeg: Double { 2 * atan((safeStreamWidth / 2) / focalPx) * 180 / .pi }
    var vfovDegIfEvaluable: Double? { isEvaluable ? vfovDeg : nil }
    var hfovDegIfEvaluable: Double? { isEvaluable ? hfovDeg : nil }
    /// 串流焦距（像素，長邊基準）：DepthPro2-B 公制換算
    /// 唯一來源（硬體 FOV 優先，見 effectiveLongEdgeFovDeg）。
    /// FOV unknown/設定無效回 nil，呼叫端誠實無深度，
    /// 不以夾值/假設 60° 冒充量測焦距。
    var focalPxStreamIfEvaluable: Double? {
        // 只認硬體 FOV 或已驗證校準 FOV：.assumed 設定值
        // （預設 60°）算出的焦距會系統性偏約 17%，
        // 首幀快照未刷新時寧可誠實無深度。
        guard isEvaluable,
              config.hasHardwareFov
                || config.usableCalibration != nil,
              focalPx.isFinite, focalPx > 0
        else { return nil }
        return focalPx
    }
    /// 長邊 512 座標系焦距（主鏡頭預期約 370–385px，
    /// 供 log 檢查）；不可評估回 nil。
    var focalPx512IfEvaluable: Double? {
        guard let f = focalPxStreamIfEvaluable else { return nil }
        return f * 512 / max(safeStreamWidth, safeStreamHeight)
    }

    // MARK: - 傾角閘門（單一真相）

    /// 有效傾角 = raw + bias；raw 非有限或設定無效回 nil。
    func effectiveTiltDeg(rawTiltDeg: Double) -> Double? {
        guard rawTiltDeg.isFinite, config.isValid else { return nil }
        return rawTiltDeg + config.safeTiltBiasDeg
    }
    /// 有效傾角是否在幾何接受域內（靜態版供無 config 的呼叫端，
    /// 傳入者須自行保證已加 bias；一般呼叫端用 instance 版）。
    static func isTiltAccepted(effectiveTiltDeg: Double) -> Bool {
        effectiveTiltDeg.isFinite
            && acceptedTiltRangeDeg.contains(effectiveTiltDeg)
    }
    func isTiltAccepted(rawTiltDeg: Double) -> Bool {
        guard let tilt = effectiveTiltDeg(rawTiltDeg: rawTiltDeg)
        else { return false }
        return Self.isTiltAccepted(effectiveTiltDeg: tilt)
    }
    /// 遲滯狀態機：wasInRange 時遲滯帶內維持 true，否則須回接受域。
    /// 注意回 true 不代表幾何可評估——遲滯帶內（48–50/90–92）
    /// 射線仍回 nil，publish 必須以 tiltGate 區分、不可給 clear。
    static func nextTiltInRange(effectiveTiltDeg: Double,
                                wasInRange: Bool) -> Bool {
        guard effectiveTiltDeg.isFinite else { return false }
        return wasInRange
            ? tiltHysteresisRangeDeg.contains(effectiveTiltDeg)
            : acceptedTiltRangeDeg.contains(effectiveTiltDeg)
    }
    func nextTiltInRange(rawTiltDeg: Double, wasInRange: Bool) -> Bool {
        guard let tilt = effectiveTiltDeg(rawTiltDeg: rawTiltDeg)
        else { return false }
        return Self.nextTiltInRange(effectiveTiltDeg: tilt,
                                    wasInRange: wasInRange)
    }
    /// 完整閘門判定（publish 整合入口）：
    /// `switch geo.tiltGate(rawTiltDeg: tilt, wasInRange: tiltInRange)`
    /// accepted 才可評估幾何/給 clear/方向；hysteresisHold 降級明示
    /// 不切暫停橫幅；paused 暫停警告。roll 另以
    /// abs(roll) <= maxRollDegForWarning 把關。
    func tiltGate(rawTiltDeg: Double, wasInRange: Bool) -> TiltGate {
        guard let tilt = effectiveTiltDeg(rawTiltDeg: rawTiltDeg)
        else { return .paused }
        if Self.acceptedTiltRangeDeg.contains(tilt) { return .accepted }
        if wasInRange, Self.tiltHysteresisRangeDeg.contains(tilt) {
            return .hysteresisHold
        }
        return .paused
    }

    /// 硬體 FOV 與設定/校準 FOV 的差（度，帶號，僅供文案/
    /// 重校提示）；硬體值無效回 nil。計算一律用硬體值；
    /// 校準差 > 容忍值（2°）由 degradedReason 明示需重校。
    /// 只比 usableCalibration——未驗證/高度已改的紀錄 FOV
    /// 已被忽略，不可拿它當「校準 FOV」比對或提示。
    func fovMismatchDeg(hardwareLongEdgeFovDeg: Double) -> Double? {
        guard hardwareLongEdgeFovDeg.isFinite,
              (30...100).contains(hardwareLongEdgeFovDeg),
              config.isValid else { return nil }
        let configured = config.usableCalibration?.longEdgeFovDeg
            ?? config.longEdgeFovDeg
        return hardwareLongEdgeFovDeg - configured
    }

    /// 3D 射線（roll 補償，P0-7）：a=右、b=下（焦距正規化），
    /// 光軸俯角 θc=90−tilt，roll φ 繞光軸旋轉 right/down 基底。
    /// 回傳射線的前進/右向/上向分量（光軸分量恆 1）。
    /// roll=0 時退化為舊 2D 公式（逐式等價，已驗算）。
    /// 符號約定：roll>0 = 手機順時針側傾（右側下沉），與
    /// WarningEngine atan2(gravity.x, -gravity.y) 一致；真機須驗證符號。
    /// fail-closed：設定/串流無效、FOV unknown、u/v 出 [0,1]、
    /// 有效傾角出接受域、|roll| > 45 一律 nil，不外推畫面外射線。
    private func ray(u: Double, v: Double, tiltDeg: Double, rollDeg: Double)
        -> (forward: Double, right: Double, up: Double)? {
        guard isEvaluable,
              let tilt = effectiveTiltDeg(rawTiltDeg: tiltDeg),
              Self.acceptedTiltRangeDeg.contains(tilt),
              u.isFinite, (0...1).contains(u),
              v.isFinite, (0...1).contains(v),
              rollDeg.isFinite, abs(rollDeg) <= Self.maxRollDegForRay
        else { return nil }
        let a = (u - 0.5) * safeStreamWidth / focalPx
        let b = (v - 0.5) * safeStreamHeight / focalPx
        let tc = (90 - tilt) * .pi / 180
        let phi = rollDeg * .pi / 180
        let mix = a * sin(phi) + b * cos(phi)   // 沿舊 down 基底的分量
        return (forward: cos(tc) - sin(tc) * mix,
                right: a * cos(phi) - b * sin(phi),
                up: -(sin(tc) + cos(tc) * mix))
    }

    /// 地面交點：回傳 (前進距離, 橫向) 公尺，皆為相機座標系
    /// （見檔頭 yaw 說明）。俯角太小（接近地平線）幾何極端敏感，
    /// 不給點值。tiltDeg 傳 raw 值，bias 由本層套用。
    func groundPoint(u: Double, v: Double, tiltDeg: Double,
                     rollDeg: Double = 0) -> (forward: Double, lat: Double)? {
        guard let r = ray(u: u, v: v, tiltDeg: tiltDeg, rollDeg: rollDeg),
              r.up < 0 else { return nil }
        let depression = atan2(-r.up, r.forward) * 180 / .pi
        guard depression >= Self.minGroundDepressionDeg,
              r.forward > 0 else { return nil }
        let t = config.safePhoneHeightM / -r.up
        let fwd = t * r.forward, lat = t * r.right
        guard fwd.isFinite, lat.isFinite, fwd > 0,
              fwd <= Self.maxEvaluableForwardM,
              abs(lat) <= Self.maxEvaluableForwardM else { return nil }
        return (forward: fwd, lat: lat)
    }

    /// 框底邊 → 水平地面距離（公尺，相機座標系 forward）。
    /// u 為框中心（roll 補償需要，預設中央欄）；tiltDeg 直立 90°、
    /// 俯視變小。注意：框底≠地面接觸點、框底邊最近點不在中心欄時
    /// （roll/寬框）此值高估最近距離，警告判定應用
    /// nearestBottomEdgePoint / distanceToBottomEdge。
    func distance(vBottom: Double, tiltDeg: Double,
                  uCenter: Double = 0.5, rollDeg: Double = 0) -> Double? {
        groundPoint(u: uCenter, v: vBottom, tiltDeg: tiltDeg,
                    rollDeg: rollDeg)?.forward
    }

    /// ⚠️ 已棄用（P0）：沿軸對齊框底邊取最近點，roll 下取到
    /// 的是空角——寬牆真距 3m、roll 25° 時底邊高側角的地面
    /// 交點約 1.5–1.9m（牆面根本不在那裡），假 danger 且
    /// lat/方向與距離不同點。改用 bottomEdgeEstimate
    /// （接觸線斜率補償＋同點 dist/lat）。
    /// 框底邊多點取最近 forward（第5輪）：沿底邊 uLeft...uRight
    /// 均勻取 sampleCount 點（含兩端），回傳 forward 最小者及其
    /// lat/u。forward 對 u 為線性分式、單調，含端點即在模型內
    /// 精確，多點取樣防模型外因素（框底不水平等）。
    /// 回傳 lat 是最近點的 lat、不是框中心：走廊判定仍須以
    /// latInterval(latM:halfWidthM:...) 檢查整個區間，不可只看此點。
    /// 任一輸入無效（u 出界、uLeft>uRight、v 出界、取樣數 <2）
    /// 回 nil；個別欄不可評估（俯角 <8° 的遠欄）跳過，全不可
    /// 評估回 nil。
    @available(*, deprecated,
               message: "roll 下取空角，改用 bottomEdgeEstimate（同點取樣）")
    func nearestBottomEdgePoint(uLeft: Double, uRight: Double,
                                vBottom: Double, tiltDeg: Double,
                                rollDeg: Double = 0, sampleCount: Int = 17)
        -> (forwardM: Double, latM: Double, u: Double)? {
        guard uLeft.isFinite, uRight.isFinite,
              (0...1).contains(uLeft), (0...1).contains(uRight),
              uLeft <= uRight,
              vBottom.isFinite, (0...1).contains(vBottom),
              (2...65).contains(sampleCount) else { return nil }
        var best: (forwardM: Double, latM: Double, u: Double)?
        for i in 0..<sampleCount {
            let u = uLeft + (uRight - uLeft) * Double(i)
                / Double(sampleCount - 1)
            guard let p = groundPoint(u: u, v: vBottom,
                                      tiltDeg: tiltDeg, rollDeg: rollDeg)
            else { continue }
            if best == nil || p.forward < best!.forwardM {
                best = (forwardM: p.forward, latM: p.lat, u: u)
            }
        }
        return best
    }

    /// 框底邊最近 forward 距離（nearestBottomEdgePoint 的距離版）。
    @available(*, deprecated,
               message: "roll 下取空角，改用 bottomEdgeEstimate（同點取樣）")
    func distanceToBottomEdge(uLeft: Double, uRight: Double,
                              vBottom: Double, tiltDeg: Double,
                              rollDeg: Double = 0) -> Double? {
        nearestBottomEdgePoint(uLeft: uLeft, uRight: uRight,
                               vBottom: vBottom, tiltDeg: tiltDeg,
                               rollDeg: rollDeg)?.forwardM
    }


    /// 框底接觸估計（同點取樣）：forward/lat/bearing 全部來自
    /// 同一個接觸點 (u, vContact)，不再距離取底邊一角、lat
    /// 取框中心（roll 下兩點可差 1m 以上，方向跟著錯）。
    struct BottomEdgeEstimate {
        /// 接觸點前進距離（公尺，相機座標系）。
        var forwardM: Double
        /// 同一接觸點的橫向位置（公尺，左負右正）。
        var latM: Double
        /// 取樣欄（框中心 u）。
        var u: Double
        /// roll 補償後的框中心接觸列 v（接觸線在中心欄的 v，
        /// 不是軸對齊框底 vBottom）。框緣 lat 應沿接觸線
        /// v(u) = vContact + contactSlopeDvDu·(u−uCenter) 取。
        var vContact: Double
        /// 地面接觸線在影像中的斜率 dv/du（等 forward 線：
        /// −(W/H)·tan(roll)）。
        var contactSlopeDvDu: Double
        /// 框底可能非接地（被樹籬/車身遮擋、框底是遮擋物
        /// 上緣而非地面接觸點）：幾何距離系統性報遠，呼叫端
        /// 須標不確定、等級改用 conservativeForwardM、擋綠。
        var possiblyNonGround: Bool
        /// 以 forwardM 為距離反推的框頂高度（公尺）：接地
        /// 假設成立時應 ≈ 物體真高；遠超類別上限或為負，
        /// 即接地假設不成立的證據。框頂不可評估時 nil。
        var impliedHeightM: Double?
        /// 等級判定用保守下界（公尺）：roll 接觸模型不確定
        /// （點接觸 vs 線接觸取幾何平均）與可能非接地
        /// （遮擋高度上限 0.8m 反推）兩者取近。顯示距離
        /// 仍用 forwardM，不可把下界冒充量測值顯示。
        var conservativeForwardM: Double
    }

    /// 框底接觸估計（P0 修復，取代底邊最近點取樣）：
    /// - roll 補償：軸對齊 bbox 的底邊不是接觸線。等 forward
    ///   的地面接觸線在影像中斜率 dv/du = −(W/H)·tan(roll)
    ///   （forward 只由 mix 決定、mix 恆定即等距線）；框底
    ///   vBottom 是接觸線的最高 v（觸地角），中心欄接觸 v
    ///   = vBottom − contactSpanFraction·½·|斜率|·框寬。
    ///   contactSpanFraction = 接觸段佔框寬比例：寬牆/車身/
    ///   長椅等線接觸 ≈1（寬牆 3m/roll25° 補償後回 3.0m，
    ///   舊最近角取樣約 1.5–1.9m 假 danger）；行人腳點
    ///   ≈0.25（框底即腳點 v，幾乎不補償）。同點取
    ///   (uCenter, vContact) 算 forward 與 lat。
    /// - 非接地偵測：框底被 0.8m 樹籬遮住的行人真距 2m，
    ///   接地假設算出 7.33m（=2·h/(h−0.8)，h=1.1），舊版
    ///   只折減 12% 幾乎不警告。改以證據判定：反推框頂
    ///   高度 impliedHeightM 超過類別上限 maxPlausibleHeightM
    ///   （樹籬例反推約 3.3m > 行人上限）、為負、或框像素
    ///   高寬比低於 minHeightWidthRatio（下半身被遮的
    ///   行人變矮胖）任一成立 → possiblyNonGround，
    ///   conservativeForwardM 以遮擋高度上限 0.8m 反推
    ///   下界 forward·(h−0.8)/h（樹籬例回 2.0m）。
    /// 輸入無效/接觸點不可評估回 nil（fail-closed）。
    func bottomEdgeEstimate(uLeft: Double, uRight: Double,
                            vTop: Double, vBottom: Double,
                            tiltDeg: Double, rollDeg: Double = 0,
                            contactSpanFraction: Double,
                            maxPlausibleHeightM: Double? = nil,
                            minHeightWidthRatio: Double? = nil)
        -> BottomEdgeEstimate? {
        guard uLeft.isFinite, uRight.isFinite,
              (0...1).contains(uLeft), (0...1).contains(uRight),
              uLeft <= uRight,
              vTop.isFinite, vBottom.isFinite,
              (0...1).contains(vTop), (0...1).contains(vBottom),
              vTop <= vBottom,
              rollDeg.isFinite,
              abs(rollDeg) <= Self.maxRollDegForRay,
              contactSpanFraction.isFinite,
              (0...1).contains(contactSpanFraction)
        else { return nil }
        let uCenter = (uLeft + uRight) / 2
        let slope = -(safeStreamWidth / safeStreamHeight)
            * tan(rollDeg * .pi / 180)
        let vContact = vBottom - contactSpanFraction * 0.5
            * abs(slope) * (uRight - uLeft)
        guard (0...1).contains(vContact),
              let p = groundPoint(u: uCenter, v: vContact,
                                  tiltDeg: tiltDeg, rollDeg: rollDeg)
        else { return nil }
        // roll 模型不確定下界：若實際是點接觸（框底即中心
        // 腳點 v），真距是不補償的中心距離（較近）；線接觸
        // 假設與點接觸假設取幾何平均，不全押任一模型。
        var conservative = p.forward
        if contactSpanFraction > 0, abs(rollDeg) > 0.5,
           let p0 = groundPoint(u: uCenter, v: vBottom,
                                tiltDeg: tiltDeg, rollDeg: rollDeg) {
            conservative = min(conservative,
                               (p.forward * p0.forward).squareRoot())
        }
        // 反推框頂高度：框頂射線在 forward=p.forward 處的高度。
        var impliedHeight: Double? = nil
        if let r = ray(u: uCenter, v: vTop, tiltDeg: tiltDeg,
                       rollDeg: rollDeg), r.forward > 0.05 {
            let height = config.safePhoneHeightM
                + p.forward * r.up / r.forward
            if height.isFinite { impliedHeight = height }
        }
        var nonGround = false
        if let impliedHeight {
            if impliedHeight < -0.1 { nonGround = true }
            if let maxH = maxPlausibleHeightM, maxH.isFinite,
               impliedHeight > maxH { nonGround = true }
        }
        if let minRatio = minHeightWidthRatio, minRatio.isFinite,
           uRight > uLeft {
            let pixelRatio = (vBottom - vTop) * safeStreamHeight
                / ((uRight - uLeft) * safeStreamWidth)
            if pixelRatio < minRatio { nonGround = true }
        }
        if nonGround {
            // 遮擋高度上限 0.8m（樹籬/車頭/矮牆）：框底在
            // 高度 z 處時真距 = 幾何距·(h−z)/h。h 本身低時
            // z 上限隨 h 收（下界不低於幾何距 25%）。
            let hgt = config.safePhoneHeightM
            let zMax = min(0.8, hgt * 0.75)
            conservative = min(conservative,
                               p.forward * (hgt - zMax) / hgt)
        }
        return BottomEdgeEstimate(
            forwardM: p.forward, latM: p.lat, u: uCenter,
            vContact: vContact, contactSlopeDvDu: slope,
            possiblyNonGround: nonGround,
            impliedHeightM: impliedHeight,
            conservativeForwardM: max(0.2, conservative))
    }

    /// 該點地面預期光軸深度 z：t = h/(-up)，z = t（光軸分量 1）。
    /// 前提：模型輸出為光軸 z；若實為徑向距離需捲尺確認（見檔頭）。
    func expectedGroundZ(vBottom: Double, tiltDeg: Double,
                         uCenter: Double = 0.5, rollDeg: Double = 0) -> Double? {
        guard let r = ray(u: uCenter, v: vBottom, tiltDeg: tiltDeg,
                          rollDeg: rollDeg), r.up < 0, r.forward > 0
        else { return nil }
        // forward ≤ 0 時 depression 會 >90° 假裝通過俯角檢查，
        // 但交點在手機後方，預期地面 z 無意義（第4輪A P1-13）。
        let depression = atan2(-r.up, r.forward) * 180 / .pi
        guard depression >= 8 else { return nil }
        let z = config.safePhoneHeightM / -r.up
        return z.isFinite && z > 0 ? z : nil
    }

    /// 深度反投影（側牆點雲用）：光軸深度 z × 射線分量 →
    /// (forward 前進、lat 橫向左負右正、heightAboveGround 離地高)，
    /// 皆公尺、相機座標系。與 expectedGroundZ 同定義
    /// （地面點 heightAboveGround ≈ 0）。射線不可評估、
    /// z 非有限/非正回 nil，不外推。
    func backProject(u: Double, v: Double, depthZ: Double,
                     tiltDeg: Double, rollDeg: Double = 0)
        -> (forward: Double, lat: Double,
            heightAboveGround: Double)? {
        guard depthZ.isFinite, depthZ > 0,
              let r = ray(u: u, v: v, tiltDeg: tiltDeg,
                          rollDeg: rollDeg)
        else { return nil }
        let forward = depthZ * r.forward
        let lat = depthZ * r.right
        let height = config.safePhoneHeightM + depthZ * r.up
        guard forward.isFinite, lat.isFinite, height.isFinite
        else { return nil }
        return (forward, lat, height)
    }

    /// 相機座標系原始點（IMU 側牆修正用）：X 右、Y 下、
    /// Z 光軸向前，點 = depthZ·(a, b, 1)，a/b 為焦距正規化
    /// 影像座標。未套任何姿態旋轉——呼叫端以
    /// AttitudeCorrection.rotateCameraPoint 單次轉世界座標，
    /// 不可再疊 backProject（會重複修正 pitch/roll）。
    /// 設定/串流/FOV 不可評估、u/v 出畫面、z 無效回 nil。
    func cameraPoint(u: Double, v: Double, depthZ: Double)
        -> (x: Double, y: Double, z: Double)? {
        guard isEvaluable, depthZ.isFinite, depthZ > 0,
              u.isFinite, (0...1).contains(u),
              v.isFinite, (0...1).contains(v)
        else { return nil }
        let a = (u - 0.5) * safeStreamWidth / focalPx
        let b = (v - 0.5) * safeStreamHeight / focalPx
        let p = (x: a * depthZ, y: b * depthZ, z: depthZ)
        guard p.x.isFinite, p.y.isFinite else { return nil }
        return p
    }

    /// 手機高度（使用者輸入，世界座標 height 的原點偏移）。
    var phoneHeightM: Double { config.safePhoneHeightM }

    /// 有效傾角 bias（IMU pitch 須扣同一 bias：pitch_eff =
    /// pitch_raw − bias，與 ray 的 tilt_eff = tilt_raw + bias
    /// 等價，禁止兩處各加一次）。
    var tiltBiasDeg: Double { config.safeTiltBiasDeg }

    /// 光軸 z → 前進水平距離倍率 = 射線 forward 分量。
    func depthZToHorizontalFactor(v: Double, tiltDeg: Double,
                                  uCenter: Double = 0.5,
                                  rollDeg: Double = 0) -> Double? {
        guard let r = ray(u: uCenter, v: v, tiltDeg: tiltDeg,
                          rollDeg: rollDeg), r.forward > 0.05 else { return nil }
        return r.forward.isFinite ? r.forward : nil
    }

    /// 橫向位置（公尺，左負右正，相機座標系）：lat = D × right/forward
    /// （真 tan，非線性 bearing 近似，邊緣不低估）。
    /// ⚠️ 舊 API 僅供相容：tilt 未給或射線不可評估時退回中央列
    /// 近似、NaN 回 0（假中心），警告/走廊判定不可用此退回值，
    /// 整合時改 lateralIfEvaluable（不可評估回 nil、fail-closed）。
    func lateral(uCenter: Double, distanceM: Double,
                 v: Double = 0.5, tiltDeg: Double? = nil,
                 rollDeg: Double = 0) -> Double {
        guard uCenter.isFinite, distanceM.isFinite else { return 0 }
        if let tiltDeg,
           let r = ray(u: uCenter, v: v, tiltDeg: tiltDeg, rollDeg: rollDeg),
           r.forward > 0.05 {
            return distanceM * r.right / r.forward
        }
        // 退回近似也用真 tan（a = (u−0.5)·W/f），不用角度線性
        // 內插再 tan——兩者在邊緣差可達一成，與主公式不一致
        // （第2輪A P1-18）。此近似無 tilt/bias/roll 資訊。
        let a = (uCenter - 0.5) * safeStreamWidth / focalPx
        return distanceM * a
    }

    /// lateral 的 fail-closed 版：射線不可評估、距離無效一律 nil，
    /// 不退回近似、不回假中心。走廊/車道判定用此版。
    func lateralIfEvaluable(uCenter: Double, distanceM: Double,
                            v: Double, tiltDeg: Double,
                            rollDeg: Double = 0) -> Double? {
        guard distanceM.isFinite, distanceM > 0,
              distanceM <= Self.maxEvaluableForwardM,
              let factor = lateralFactor(u: uCenter, v: v,
                                         tiltDeg: tiltDeg,
                                         rollDeg: rollDeg)
        else { return nil }
        let lat = distanceM * factor
        return lat.isFinite ? lat : nil
    }

    /// 橫向倍率 lat = 水平距離 × lateralFactor（即 ray 的
    /// right/forward，含 v/tilt/roll/bias）。射線不可評估（傾角
    /// 出界/roll 過大/forward 太小/FOV unknown）回 nil，不退回
    /// 近似——深度未知層掃描以此把關，近似值會讓側傾時走廊判定
    /// 系統性偏且無法與「不可評估」區分（第3輪整合）。
    func lateralFactor(u: Double, v: Double, tiltDeg: Double,
                       rollDeg: Double = 0) -> Double? {
        guard let r = ray(u: u, v: v, tiltDeg: tiltDeg,
                          rollDeg: rollDeg),
              r.forward > 0.05 else { return nil }
        let f = r.right / r.forward
        return f.isFinite ? f : nil
    }

    /// 在距離 D 處畫面可見的橫向半寬（公尺，hfov 平面近似）。
    /// ⚠️ 舊 API：只含 hfov、假設光軸水平且無 roll，閃避車道與
    /// 近距離盲區判定必須用 visibleLatRangeM（含 tilt/roll）；
    /// FOV unknown/mismatched 或 D 無效時回 0（保守堵路，非量測）。
    @available(*, deprecated,
               message: "車道/盲區判定改用 visibleLatRangeM；粗估改用 visibleHalfWidthMIfKnown")
    func visibleHalfWidthM(atDistanceM d: Double) -> Double {
        guard d.isFinite, d > 0, isEvaluable else { return 0 }
        switch config.effectiveFOVKnowledge {
        case .unknown, .mismatched: return 0
        case .hardwareVerified, .calibrated, .assumed: break
        }
        return d * tan(hfovDeg * .pi / 360)
    }

    /// visibleHalfWidthM 的 Optional 版：FOV unknown/mismatched、
    /// 設定/串流無效、D 無效回 nil。仍是 hfov 平面粗估，
    /// 地面可見範圍以 visibleLatRangeM 為準。
    func visibleHalfWidthMIfKnown(atDistanceM d: Double) -> Double? {
        guard d.isFinite, d > 0, d <= Self.maxEvaluableForwardM,
              isEvaluable else { return nil }
        switch config.effectiveFOVKnowledge {
        case .unknown, .mismatched: return nil
        case .hardwareVerified, .calibrated, .assumed: break
        }
        let half = d * tan(hfovDeg * .pi / 360)
        return half.isFinite ? half : nil
    }

    /// 前進距離 D 處地面可見橫向範圍 [left, right]（公尺，左負
    /// 右正，相機座標系），含 tilt/bias 與 roll（第2輪A P0-2）：
    /// 舊 visibleHalfWidthM 只用 hfov，tilt 偏直時地面在該距離的
    /// 可見寬度與 hfov 平面不同、roll 時左右不對稱，車道可能被
    /// 導向實際看不見的一側。
    /// 解法：對左右緣 u=0/1，由 forward=D 反解射線的 mix 分量
    /// （mix = (h·cosθc − D·sinθc)/(D·cosθc + h·sinθc)，
    /// θc=90−tilt），再還原 b 與 lat；反解的 v 超出畫面時改以
    /// 畫面上/下緣與 forward=D 平面的交線為邊界，無交線
    /// （該距離地面整段在畫面外）回 nil，不假裝可見
    /// （第4輪A P0-3）。回傳範圍不保證跨 0，呼叫端須逐側
    /// 檢查 left ≤ −走廊半寬、right ≥ +走廊半寬。
    /// FOV unknown/mismatched 回 nil（第5輪）：FOV 不符時可見
    /// 範圍系統性錯，車道判定兩側皆堵、只給 stop。
    func visibleLatRangeM(atForwardM d: Double, tiltDeg: Double,
                          rollDeg: Double = 0) -> (left: Double, right: Double)? {
        guard d.isFinite, d > 0, d <= Self.maxEvaluableForwardM,
              rollDeg.isFinite, abs(rollDeg) <= Self.maxRollDegForRay,
              isEvaluable,
              let tilt = effectiveTiltDeg(rawTiltDeg: tiltDeg),
              Self.acceptedTiltRangeDeg.contains(tilt) else { return nil }
        // Q5 俯角守衛（堵 roll fallback）：d 處地面
        // 俯角 atan(h/d) 小於 minGroundDepressionDeg
        // 時整段地面不可評估。舊版 roll≠0 時 edgeLat
        // 以畫面邊緣交線反解出 lat，低高度（h=0.8、
        // 6m 俯角約 7.6°）仍回可見範圍假覆蓋；
        // groundPoint 早有 8° 守衛，此處同源補上，
        // 不放寬 8°。
        guard d <= config.safePhoneHeightM
                / tan(Self.minGroundDepressionDeg * .pi / 180)
        else { return nil }
        switch config.effectiveFOVKnowledge {
        case .unknown, .mismatched: return nil
        case .hardwareVerified, .calibrated, .assumed: break
        }
        let tc = (90 - tilt) * .pi / 180
        let phi = rollDeg * .pi / 180
        let hgt = config.safePhoneHeightM
        let denom = d * cos(tc) + hgt * sin(tc)
        guard denom > 0.01, cos(phi) > 0.5 else { return nil }
        let mix = (hgt * cos(tc) - d * sin(tc)) / denom
        func edgeLat(u: Double) -> Double? {
            let a = (u - 0.5) * safeStreamWidth / focalPx
            let b = (mix - a * sin(phi)) / cos(phi)
            let v = 0.5 + b * focalPx / safeStreamHeight
            if (0...1).contains(v),
               let p = groundPoint(u: u, v: v, tiltDeg: tiltDeg,
                                   rollDeg: rollDeg) {
                return p.lat
            }
            // v 在畫面外（第4輪A P0-3）：舊版以夾住的邊界射線
            // lat 按距離比例縮放 ×0.9，tilt=90°、D=1.2m 時
            // 地面整段在畫面下緣外（盲區約 1.9m）仍回 ±0.35m
            // 假可見範圍。正確邊界是畫面上/下緣與 forward=D
            // 平面的交線：mix 已由 D 決定，沿 vc 列反解 a，
            // u 落在畫面內才有該側可見邊界；roll=0 且 v 出界
            // 代表該距離地面整段不可見，回 nil（fail-closed）。
            let vc = min(max(v, 0), 1)
            let bEdge = (vc - 0.5) * safeStreamHeight / focalPx
            guard abs(sin(phi)) > 0.01 else { return nil }
            let aEdge = (mix - bEdge * cos(phi)) / sin(phi)
            let uEdge = 0.5 + aEdge * focalPx / safeStreamWidth
            guard (0...1).contains(uEdge),
                  let r = ray(u: uEdge, v: vc, tiltDeg: tiltDeg,
                              rollDeg: rollDeg),
                  r.forward > 0.05 else { return nil }
            return d * r.right / r.forward
        }
        guard let left = edgeLat(u: 0), let right = edgeLat(u: 1),
              left.isFinite, right.isFinite, left < right,
              abs(left) <= Self.maxEvaluableForwardM,
              abs(right) <= Self.maxEvaluableForwardM else { return nil }
        return (left: left, right: right)
    }

    /// 幾何覆蓋評估（Q5 單一真相）：逐平面驗
    /// visibleLatRangeM 覆蓋 ±coverageHalfWidthM
    /// （±0.6m，與 PiP 藍帶一致且不低於現行
    /// publish 1.2m 標準；3m/6m 舊 PiP 只驗
    /// ±0.3m 走廊半寬，本評估統一 ±0.6m 更嚴）。
    /// maxEvaluableGroundM = 自 1.2m 起連續通過的
    /// 最遠平面（中間平面失敗即截斷，roll 下不
    /// 假設單調、遠平面偶然通過不橋接中間缺口）；
    /// left/rightThroughM 同理逐側連續通過距離，
    /// 供方向分級（該側覆蓋通過才可往該側閃）。
    struct CoverageAssessment: Equatable {
        var geometryCovered3m: Bool = false
        var geometryCovered6m: Bool = false
        var maxEvaluableGroundM: Double = 0
        var leftCoveredThroughM: Double = 0
        var rightCoveredThroughM: Double = 0
        var firstFailingPlaneM: Double? = nil
        /// 全部平面（1.2–6m）皆覆蓋 ±0.6m。
        var isComplete: Bool { geometryCovered6m }
    }
    func coverageAssessment(tiltDeg: Double,
                            rollDeg: Double = 0)
        -> CoverageAssessment {
        var result = CoverageAssessment()
        var contiguous = true
        var leftContiguous = true
        var rightContiguous = true
        for plane in Self.coveragePlanesM {
            let range = visibleLatRangeM(
                atForwardM: plane, tiltDeg: tiltDeg,
                rollDeg: rollDeg)
            let leftOK = range.map {
                $0.left <= -Self.coverageHalfWidthM
            } ?? false
            let rightOK = range.map {
                $0.right >= Self.coverageHalfWidthM
            } ?? false
            if leftContiguous, leftOK {
                result.leftCoveredThroughM = plane
            } else { leftContiguous = false }
            if rightContiguous, rightOK {
                result.rightCoveredThroughM = plane
            } else { rightContiguous = false }
            if leftOK, rightOK {
                if contiguous {
                    result.maxEvaluableGroundM = plane
                }
                if plane == 3.0 {
                    result.geometryCovered3m = contiguous
                }
                if plane == Self.coverageClaimM {
                    result.geometryCovered6m = contiguous
                }
            } else {
                if result.firstFailingPlaneM == nil {
                    result.firstFailingPlaneM = plane
                }
                contiguous = false
            }
        }
        return result
    }

    /// 走廊盲區（保守語意，降級判定用）：畫面下緣地面交點中
    /// lat 落在覆蓋帶 ±coverageHalfWidthM 內者，forward 的
    /// 最大值——走廊內任一橫向位置的地面要到此距離外才
    /// 看得見。roll 時走廊高側盲區明顯大於中央欄（例
    /// tilt80/roll25°：走廊 1.55m、中央欄 1.43m、下緣最小
    /// 1.16m），舊版多欄取最小（「最近看得見的地面」）或
    /// 只算中央欄都會低估走廊盲區、danger 範圍一側看不見
    /// 仍不降級。注意此值不保證覆蓋帶 ±0.6m 橫向全覆蓋
    /// （窄 hfov 下近處本就覆蓋不滿），橫向覆蓋另以
    /// visibleLatRangeM 逐側檢查，兩者不可互相替代。
    /// 走廊段在下緣完全不可見（無交點 lat 落入走廊）或
    /// 中央欄不可評估回 nil（fail-closed，呼叫端以哨兵
    /// 降級，不可當 0）。
    func corridorBlindZoneM(tiltDeg: Double, rollDeg: Double = 0,
                            corridorHalfWidthM: Double
                                = GroundGeometry.coverageHalfWidthM)
        -> Double? {
        guard corridorHalfWidthM.isFinite,
              corridorHalfWidthM > 0, corridorHalfWidthM <= 2,
              groundPoint(u: 0.5, v: 1.0, tiltDeg: tiltDeg,
                          rollDeg: rollDeg) != nil
        else { return nil }
        var worst: Double? = nil
        var validCount = 0
        let sampleCount = 257
        for i in 0..<sampleCount {
            let u = Double(i) / Double(sampleCount - 1)
            guard let p = groundPoint(u: u, v: 1.0,
                                      tiltDeg: tiltDeg,
                                      rollDeg: rollDeg)
            else { continue }
            validCount += 1
            if abs(p.lat) <= corridorHalfWidthM {
                worst = max(worst ?? p.forward, p.forward)
            }
        }
        // 下緣過半欄位不可評估時取樣不可信，不給部分結果。
        guard validCount >= sampleCount / 2 else { return nil }
        return worst
    }

    /// 盲區。未給 uCenter（預設）= 走廊盲區
    /// （corridorBlindZoneM，保守最大值，降級判定用）；
    /// 給定 uCenter = 該欄下緣地面距離，僅供框底裁切上限
    /// （框所在欄），不可拿中央欄（uCenter: 0.5）當走廊
    /// 盲區做降級判定——roll 時系統性低估（見上）。
    func blindZoneM(tiltDeg: Double, rollDeg: Double = 0,
                    uCenter: Double? = nil) -> Double? {
        if let uCenter {
            return distance(vBottom: 1.0, tiltDeg: tiltDeg,
                            uCenter: uCenter, rollDeg: rollDeg)
        }
        return corridorBlindZoneM(tiltDeg: tiltDeg, rollDeg: rollDeg)
    }

    /// 框底裁切距離上限（保守）：框底邊 uLeft...uRight 各欄
    /// 下緣盲區的最小值。裁切框真實接觸欄未知，用框中心欄
    /// 在 roll 高側會把上限放太遠、danger 被上限吞掉；取
    /// 框寬內最小值是警告保守方向（可能高估貼近、不可
    /// 當量測值顯示）。整合時取代 blindZoneM(uCenter:
    /// 框中心欄) 做裁切/tooClose 上限。輸入無效或框寬內
    /// 無可評估欄回 nil（呼叫端 fail-closed 以 danger
    /// 半徑為上限，不可退回中央欄）。
    func clippedBottomCapM(uLeft: Double, uRight: Double,
                           tiltDeg: Double, rollDeg: Double = 0)
        -> Double? {
        guard uLeft.isFinite, uRight.isFinite,
              (0...1).contains(uLeft), (0...1).contains(uRight),
              uLeft <= uRight else { return nil }
        let sampleCount = 33
        var cap: Double? = nil
        for i in 0..<sampleCount {
            let u = uLeft + (uRight - uLeft) * Double(i)
                / Double(sampleCount - 1)
            guard let d = distance(vBottom: 1.0, tiltDeg: tiltDeg,
                                   uCenter: u, rollDeg: rollDeg)
            else { continue }
            cap = min(cap ?? d, d)
        }
        return cap
    }

    /// 有效傾角上限由盲區反推（roll=0 公式；roll 非零時盲區另以
    /// blindZoneM 實算把關，此值僅供提示文案）。回傳 raw tilt
    /// 上限（已扣 bias，呼叫端直接與感測器 tilt 比較）。
    /// ⚠️ 舊 API 非 Optional：blindLimit 無效時以 dangerDistM 代入、
    /// 設定無效時以夾值換算，僅供文案；判定改 maxTiltDegIfEvaluable。
    func maxTiltDeg(blindLimitM: Double) -> Double {
        let limit = blindLimitM.isFinite ? max(blindLimitM, 0.1) : 1.2
        let tilt = 90 + vfovDeg / 2
            - atan(config.safePhoneHeightM / limit) * 180 / .pi
            - config.safeTiltBiasDeg
        // 不夾到 50：上限 <50 代表有效傾角範圍內盲區都超標，
        // 文案須誠實呈現而非假裝 50° 可用（P1-18）；只夾物理界。
        return min(max(tilt, 0), 90)
    }

    /// maxTiltDeg 的 fail-closed 版：設定/串流無效、FOV unknown、
    /// blindLimit 無效回 nil。
    func maxTiltDegIfEvaluable(blindLimitM: Double) -> Double? {
        guard isEvaluable, blindLimitM.isFinite, blindLimitM > 0,
              blindLimitM <= Self.maxEvaluableForwardM else { return nil }
        return maxTiltDeg(blindLimitM: blindLimitM)
    }

    /// 傾角＋欄位＋roll 感知的框底邊下限（第5輪）：在欄 u、roll φ
    /// 下，地面 forward = maxDistanceM 對應的 v；框底 vBottom ≥ 此值
    /// 才可能在 maxDistanceM 內。由 forward=D 反解 mix（同
    /// visibleLatRangeM），再 b = (mix − a·sinφ)/cosφ 還原 v，
    /// 與 groundPoint 逐式一致（Python 複算：反解 v 代回
    /// groundPoint 得 forward = D）。
    /// 舊版只算中央欄、無 roll：tilt70/roll25 時門檻 v=0.331，
    /// 低側 u=1 該 v 的地面 forward 僅 3.45m——低側 3.5–7m 的
    /// 真障礙全被門檻誤濾；新版 u=1 門檻 v≈0.182、高側 u=0
    /// v≈0.444，各欄有效距離一致回到 maxDistanceM。
    /// 回傳不夾 [0,1]：<0 代表整欄都在 maxDistanceM 內（全放行）、
    /// >1 代表整欄都在其外（比較自然全擋），夾值會掩蓋這兩種
    /// 語意。輸入無效（u 出界、傾角出接受域、|roll|>45、
    /// D 無效、FOV unknown、設定無效）回 nil，呼叫端須 fail-closed
    /// （該幀不建新 track 或整幀降級），不可退回舊門檻。
    func minVBottom(u: Double, tiltDeg: Double, rollDeg: Double = 0,
                    maxDistanceM: Double) -> Double? {
        guard isEvaluable,
              u.isFinite, (0...1).contains(u),
              rollDeg.isFinite, abs(rollDeg) <= Self.maxRollDegForRay,
              maxDistanceM.isFinite, maxDistanceM > 0,
              maxDistanceM <= Self.maxEvaluableForwardM,
              let tilt = effectiveTiltDeg(rawTiltDeg: tiltDeg),
              Self.acceptedTiltRangeDeg.contains(tilt) else { return nil }
        let tc = (90 - tilt) * .pi / 180
        let phi = rollDeg * .pi / 180
        guard cos(phi) > 0.5 else { return nil }
        let hgt = config.safePhoneHeightM
        let denom = maxDistanceM * cos(tc) + hgt * sin(tc)
        guard denom > 0.01 else { return nil }
        let mix = (hgt * cos(tc) - maxDistanceM * sin(tc)) / denom
        let a = (u - 0.5) * safeStreamWidth / focalPx
        let b = (mix - a * sin(phi)) / cos(phi)
        let v = 0.5 + b * focalPx / safeStreamHeight
        return v.isFinite ? v : nil
    }

    /// 框版 minVBottom：取框底邊 uLeft...uRight 內最寬鬆（最小）
    /// 門檻——底邊任一欄在 maxDistanceM 內即保留，不因中心欄
    /// 在高側被誤濾。v 門檻對 u 線性，最小值在端點，取兩端即可。
    /// 整合簽名：`geo.minVBottom(uLeft: Double(det.bbox.minX),
    /// uRight: Double(det.bbox.maxX), tiltDeg: snap.tilt,
    /// rollDeg: snap.roll, maxDistanceM: 7.0)`，nil 時該框不進
    /// 候選（fail-closed），取代舊的單一中央欄門檻。
    func minVBottom(uLeft: Double, uRight: Double, tiltDeg: Double,
                    rollDeg: Double = 0, maxDistanceM: Double) -> Double? {
        guard uLeft.isFinite, uRight.isFinite, uLeft <= uRight,
              let vL = minVBottom(u: uLeft, tiltDeg: tiltDeg,
                                  rollDeg: rollDeg,
                                  maxDistanceM: maxDistanceM),
              let vR = minVBottom(u: uRight, tiltDeg: tiltDeg,
                                  rollDeg: rollDeg,
                                  maxDistanceM: maxDistanceM)
        else { return nil }
        return min(vL, vR)
    }

    /// 舊中央欄門檻（無 u/roll）：roll 時低側有效偵測距離被砍
    /// （見新版說明），僅為相容保留。無效輸入回 1（擋下絕大多數
    /// 框，保守但非量測）。整合時改 minVBottom(uLeft:uRight:...)。
    @available(*, deprecated,
               message: "改用 minVBottom(uLeft:uRight:tiltDeg:rollDeg:maxDistanceM:)，舊版 roll 時低側距離被砍")
    func minVBottom(tiltDeg: Double, maxDistanceM: Double) -> Double {
        // roll=0、u=0.5 時與舊真 tan 反推式等價（複算一致）；
        // 傾角出接受域/輸入無效回 1 fail-closed，不再夾值放行。
        minVBottom(u: 0.5, tiltDeg: tiltDeg, rollDeg: 0,
                   maxDistanceM: maxDistanceM).map {
            min(max($0, 0), 1)
        } ?? 1
    }

    /// 框底裁切：框底邊貼齊畫面下緣，真實底邊在畫面外，
    /// 真實距離 ≤ 盲區（不是等於盲區）。門檻留 2% 給偵測抖動；
    /// 底邊恰在下緣的框同樣無法分辨，一律保守視為裁切。
    /// NaN 回 false 只是「無法證明裁切」，不是「未裁切」的證據；
    /// vBottom 無效的框應在候選 guard 先擋，不可依此放行。
    func isBottomClipped(vBottom: Double) -> Bool {
        vBottom.isFinite && vBottom >= 0.98
    }

    // MARK: - yaw（未量測，敏感度輔助）

    /// yaw 誤差造成的 lat 偏移量（公尺，絕對值）：
    /// |forward · tan(yawError)|。例：10°、3m → 0.53m；
    /// 5°、3m → 0.26m；10°、1.2m（danger）→ 0.21m。
    /// 走廊半寬 0.3m 下 yaw 是 lat 的主導誤差源，不可忽略。
    static func latShiftFromYawM(forwardM: Double,
                                 maxYawErrorDeg: Double) -> Double? {
        guard forwardM.isFinite, forwardM > 0,
              forwardM <= maxEvaluableForwardM,
              maxYawErrorDeg.isFinite,
              abs(maxYawErrorDeg) <= 45 else { return nil }
        let shift = abs(forwardM * tan(maxYawErrorDeg * .pi / 180))
        return shift.isFinite ? shift : nil
    }

    /// 相機座標系 → 行走座標系旋轉。yawDeg > 0 = 光軸水平投影
    /// 在行走方向右側（手機朝右偏）。yaw 未量測時不可假裝 0：
    /// 呼叫端要嘛以 uncertainty 的 yaw 項放大區間，要嘛有真實
    /// yaw 來源（磁力計/步態）才呼叫此換算，符號須真機驗證。
    static func cameraToWalking(forwardM: Double, latM: Double,
                                yawDeg: Double)
        -> (forwardM: Double, latM: Double)? {
        guard forwardM.isFinite, latM.isFinite, yawDeg.isFinite,
              abs(forwardM) <= maxEvaluableForwardM,
              abs(latM) <= maxEvaluableForwardM,
              abs(yawDeg) <= 45 else { return nil }
        let psi = yawDeg * .pi / 180
        let fwd = forwardM * cos(psi) - latM * sin(psi)
        let lat = forwardM * sin(psi) + latM * cos(psi)
        guard fwd.isFinite, lat.isFinite else { return nil }
        return (forwardM: fwd, latM: lat)
    }

    // MARK: - 不確定性（距離/校準/FOV/yaw）

    /// forward 相對不確定性（第5輪）：未校準 2–3m 約 ±15%、
    /// 5m 約 25%、更遠續增（3m 後每公尺 +5%，封頂 40%）；
    /// 驗證校準以 holdout 誤差為準（下限 5%、3m 後每公尺 +1%，
    /// 封頂 25%——holdout 通常只驗到近距離，遠距不可沿用近距
    /// 誤差宣稱）。FOV assumed 再 +5%、mismatched +15%；
    /// FOV unknown/設定無效/距離無效回 nil（fail-closed）。
    func relativeDistanceUncertainty(atForwardM d: Double) -> Double? {
        guard d.isFinite, d > 0, d <= Self.maxEvaluableForwardM,
              config.isValid else { return nil }
        var base: Double
        if config.isCalibrationVerified,
           let holdout = config.usableCalibration?
               .holdoutMaxRelativeError {
            base = min(0.25, max(holdout, 0.05)
                       + max(0, d - 3) * 0.01)
        } else {
            base = min(0.40, 0.15 + max(0, d - 3) * 0.05)
        }
        // 校準 FOV 與硬體差 >2°：bias＋硬體焦距組合未驗證，
        // holdout 誤差不可沿用，不確定性加寬（degradedReason
        // 同步降級需重校）。
        if config.calibrationFovMismatchesHardware {
            base = min(0.45, base + 0.10)
        }
        switch config.effectiveFOVKnowledge {
        case .unknown:
            return nil
        case .mismatched:
            return min(0.55, base + 0.15)
        case .assumed:
            // 驗證校準時 effective 已是 .calibrated，不會走到這裡；
            // assumed 加寬只套未校準。
            return min(0.45, base + 0.05)
        case .hardwareVerified, .calibrated:
            return base
        }
    }

    /// 完整不確定性估計：forward/lat 絕對值（公尺）。
    /// maxYawErrorDeg 預設 10°（手持低頭看手機的合理上界，
    /// 非量測值；呼叫端有更好依據時傳入並註明來源）。
    /// 任一輸入無效回 nil，呼叫端不可退回點值判定。
    func uncertainty(forwardM: Double, latM: Double = 0,
                     halfWidthM: Double = 0,
                     maxYawErrorDeg: Double = 10) -> GeometryUncertainty? {
        guard latM.isFinite, abs(latM) <= Self.maxEvaluableForwardM,
              halfWidthM.isFinite, (0...10).contains(halfWidthM),
              maxYawErrorDeg.isFinite, (0...45).contains(maxYawErrorDeg),
              let rel = relativeDistanceUncertainty(atForwardM: forwardM),
              let yawShift = Self.latShiftFromYawM(
                forwardM: forwardM, maxYawErrorDeg: maxYawErrorDeg)
        else { return nil }
        return GeometryUncertainty(
            forwardRelative: rel,
            forwardM: forwardM * rel,
            latM: abs(latM) * rel + halfWidthM * rel + yawShift,
            isCalibrationVerified: config.isCalibrationVerified)
    }

    /// 放大後半寬：halfWidth × (1 + 相對不確定性)。不含 yaw
    /// （yaw 移中心、不改寬度，中心偏移由 latInterval 吸收）。
    func expandedHalfWidthM(halfWidthM: Double,
                            atForwardM d: Double) -> Double? {
        guard halfWidthM.isFinite, (0...10).contains(halfWidthM),
              let rel = relativeDistanceUncertainty(atForwardM: d)
        else { return nil }
        return halfWidthM * (1 + rel)
    }

    /// lat 區間（含半寬、比例誤差與 yaw 偏移）：走廊/車道重疊
    /// 判定用此區間，不可用 lat ± halfWidth 點值區間。
    func latInterval(latM: Double, halfWidthM: Double,
                     atForwardM d: Double,
                     maxYawErrorDeg: Double = 10)
        -> (left: Double, right: Double)? {
        guard let unc = uncertainty(forwardM: d, latM: latM,
                                    halfWidthM: halfWidthM,
                                    maxYawErrorDeg: maxYawErrorDeg)
        else { return nil }
        let left = latM - halfWidthM - unc.latM
        let right = latM + halfWidthM + unc.latM
        guard left.isFinite, right.isFinite, left <= right else { return nil }
        return (left: left, right: right)
    }

    /// 顯示分桶：<2m 以 0.2、2–4m 以 0.5、4–6m 以 1m 為單位；
    /// 區間 ±max(0.4m, 相對不確定性)，端點桶量化。禁止 0.1m 假精確。
    /// 距離含深度成分且深度尺度未校準時，呼叫端須傳
    /// depthScaleCalibrated: false（取自 DepthMap.scaleCalibrated），
    /// 區間放寬到未校準誤差上界（DepthEstimator 單一來源），
    /// 不可用 ±25% 的窄區間冒充未校準深度的精確度。預設 true
    /// 僅供純幾何距離；幾何本身未校準另由 degradedReason 呈現，
    /// 且區間寬度取幾何不確定性與 25% 的較大者（第5輪：未校準
    /// 5m+ 誤差 >25%，舊版固定 25% 低估）。FOV unknown/設定無效
    /// 回「距離未知」，不印假區間。
    func displayRange(distanceM: Double,
                      depthScaleCalibrated: Bool = true) -> String {
        guard distanceM.isFinite, distanceM > 0 else { return "距離未知" }
        guard let geoRel = relativeDistanceUncertainty(
                atForwardM: min(distanceM, Self.maxEvaluableForwardM))
        else { return "距離未知" }
        if distanceM > 6 { return "6公尺以上" }
        let fraction = max(depthScaleCalibrated
            ? 0.25 : DepthEstimator.uncalibratedScaleErrorUpperBound,
            geoRel)
        let spread = max(0.4, distanceM * fraction)
        // 端點依分桶量化（lo 向下、hi 向上），與檔頭宣稱一致；
        // 舊版直接印 %.1f，與「禁止 0.1m 假精確」自相矛盾（P1-18）。
        let step = distanceM < 2 ? 0.2 : distanceM < 4 ? 0.5 : 1.0
        var lo = max(0.2, ((distanceM - spread) / step).rounded(.down) * step)
        var hi = min(6.0, ((distanceM + spread) / step).rounded(.up) * step)
        if hi <= lo { hi = min(6.0, lo + step) }
        if lo >= hi { lo = max(0.2, hi - step) }
        return String(format: "約 %.1f–%.1f 公尺", lo, hi)
    }
}
