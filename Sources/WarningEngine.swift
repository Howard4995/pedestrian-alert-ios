import SwiftUI
import UIKit
import AVFoundation
import CoreMedia
import CoreMotion
import CoreVideo
import CoreML
import Foundation
import Darwin
import os

/// 警告等級。綠色 clear 只在「全齊備」時出現（相機/模型/傾角就緒、
/// 未降級）；任何一項缺失 → degraded 黃色，禁止假安全。
enum WarningLevel: Int, Comparable {
    case notReady = 0
    case degraded = 1
    case clear = 2
    case caution = 3
    case danger = 4
    static func < (a: WarningLevel, b: WarningLevel) -> Bool { a.rawValue < b.rawValue }
}

/// BEV 與巨字共用的障礙物（對齊網頁版 state.obstacles）。
struct Obstacle: Identifiable {
    var id: String
    var label: String
    var superClass: SuperClass
    var dist: Double?          // 公尺，nil = 距離未知
    var lat: Double?           // 橫向公尺，左負右正
    var bearing: Double        // 度，左負右正
    var level: WarningLevel    // clear / caution / danger
    var inCorridor: Bool
    var tooClose: Bool
    var depthUnknown: Bool
    var distText: String
    var distRangeText: String
    var ttcText: String
    var srcText: String
    /// 橫向半寬（公尺）：走廊判定看區間 [lat−halfWidth, lat+halfWidth]
    /// 與走廊 [−0.3, 0.3]（總寬 60cm）是否重疊，不只看中心點——寬車中心在走廊外、
    /// 車身已侵入走廊時不可漏。未知障礙無寬度資訊，給保守預設。
    var halfWidth: Double = 0.35
    /// 實測物理寬度（公尺）：bbox 左右緣 lat 跨度（已知）或深度區塊跨度（未知），不含不確定性餘裕。nil=無法反推。
    var widthM: Double? = nil
    /// 實測物理高度（公尺）：目前只有 ARKit 牆面
    /// planeExtent.height。非 nil 時雷達畫寬×高牆面薄板
    /// （同空間比例），不是邊長=widthM 的正方體。
    var heightM: Double? = nil
    /// 數值 TTC（秒）：實測接近速率算出者優先；無實測時以
    /// dist/walkSpeed 先驗供目標挑選排序（不進等級判定、不顯示文字，
    /// 避免把假設冒充實測倒數）。
    var ttc: Double? = nil
    /// ttc 是否實測（排序不可把先驗與實測混比，P0-6）。
    var ttcIsMeasured: Bool = false
    /// 寬度被畫面/掃描邊緣截斷（已知框貼左右緣、未知區塊
    /// touchesScanEdge）：halfWidth 已含餘裕但真實寬度仍未知。
    /// 必須一路貫穿到 avoidDirection 再加餘裕，不可在未知層
    /// 轉 Obstacle 時丟棄，否則閃避車道貼著低估的區間邊緣導
    /// （第3輪整合）。
    var widthTruncated: Bool = false
    /// 第5輪：未確認障礙（已知新框第1幀／未知單圖）。必須進
    /// all 供 laneBlocked 擋車道，不可等確認後才存在，否則
    /// 方向先承諾進它站的車道。publish 對走廊內 caution
    /// 以上 provisional 一律當警告目標給聲震，遠距方向
    /// 保守 stop，不有等級卻沉默。
    var provisional: Bool = false
    /// dist 是上限而非實測平面（框底裁切/貼臉：真實距離
    /// ≤ dist）。車道可見性不可只驗 dist 平面，須驗更近平面。
    var distIsUpperBound: Bool = false
    /// lat 1σ 式不確定性（公尺，未校準時放大）：車道間隙
    /// 須含此量，不可用固定 0.1m 假裝精確。
    var latUncertainty: Double = 0.15
    /// 第5輪整合：前方寬塊阻擋（DepthEstimator blocksAhead）：
    /// publish 強制 stop，不給閃避方向。
    var blocksAhead: Bool = false
    /// 橫向裁切側（Detector clippedLeft/Right）：lat 是界
    /// 不是中心真值，走廊/車道區間往裁切側延伸。
    var clippedLeft: Bool = false
    var clippedRight: Bool = false
    /// weak 未知（maxCautionOnly）：等級封頂 caution，
    /// 近距 provisional 亦然，不可重算時洗成 danger。
    var maxCautionOnly: Bool = false
    /// 無實測接近速率的 coasting 沿用（已知漏偵測／未知
    /// 短窗沿用且 rate 未實測）：位置是舊實測、非本幀確認，
    /// 可警告、不可單獨產生閃避方向（publish/avoidDirection
    /// 強制 stop，fail-closed）；作為車道障礙仍照常擋車道。
    var coastUncertain: Bool = false
    /// 決策區間相對 lat 的偏移（右牆維修 C-lite）：
    /// 區間 = [lat+latLoOff, lat+latHiOff]，含 pad 與
    /// 截斷側 +0.4，非對稱。inCorridor 以區間與
    /// [-0.3, 0.3] 重疊判定；avoidDirection 仍用對稱
    /// halfWidth 保守不放寬。nil = 無區間資訊，退舊
    /// 對稱判定（fail-closed）。已知 YOLO 障礙為 nil。
    var latLoOff: Double? = nil
    var latHiOff: Double? = nil
}

/// 深度圖擷取當下的姿態/幾何設定（第3輪整合）：深度圖可被
/// 後續 1.2 秒內的幀重用，median/未知掃描的 z→水平、預期
/// 地面、橫向倍率必須以擷取姿態算，不可用當下幀姿態——
/// 手機在圖齡期間轉動時，當下 tilt/roll 會把舊圖的地面
/// 預期與橫向位置全算錯。高度/FOV/串流尺寸同理一併保存，
/// 設定在圖齡期間被改也不污染舊圖換算。
private struct DepthCapturePose {
    var tiltDeg: Double
    var rollDeg: Double
    var phoneHeightM: Double
    var longEdgeFovDeg: Double
    var streamWidth: Double
    var streamHeight: Double
    /// 擷取當下 heading（度，attitude yaw；nil=未量測）。
    /// 未知快取 lat 是擷取座標系，發出時須以 heading 差
    /// 旋轉補償轉向，不可原樣當當下 lat（第5輪P1）。
    var yawDeg: Double? = nil
    /// 擷取當下 IMU 姿態修正（pitch/roll/狀態/配對延遲）：
    /// 側牆點雲以此轉世界座標，不可用偵測當下即時 IMU。
    var correction: AttitudeCorrection? = nil
    var tiltBiasDeg: Double = 0
    /// 擷取當下 FOV 知識/校準紀錄（第5輪整合）：舊圖換算
    /// 不可用後來才確認的 FOV 狀態洗白。
    var fovKnowledge: FOVKnowledge = .assumed
    var calibration: GeometryCalibration? = nil
    var geometryCalibrated: Bool = false
    /// 擷取當下硬體 FOV：已知時焦距以此算（設定值僅
    /// fallback 未驗證），舊圖換算不可用後來的值洗白。
    var hardwareFovDeg: Double? = nil

    var geometry: GroundGeometry {
        var geo = GroundGeometry(config: GeometryConfig(
            phoneHeightM: phoneHeightM,
            longEdgeFovDeg: longEdgeFovDeg,
            tiltBiasDeg: tiltBiasDeg,
            calibrated: geometryCalibrated,
            calibration: calibration,
            fovKnowledge: fovKnowledge,
            hardwareLongEdgeFovDeg: hardwareFovDeg))
        geo.streamWidth = streamWidth
        geo.streamHeight = streamHeight
        return geo
    }
}

/// 深度圖＋擷取姿態成對保存（depthLock 保護），不可只存圖
/// 再拿當下姿態湊。
private struct DepthMapSnapshot {
    var map: DepthEstimator.DepthMap
    var pose: DepthCapturePose
}

/// 單一警告狀態：橫幅、巨字、BEV、聲音、震動全部讀這一份，同幀同源。
struct WarningState {
    var level: WarningLevel = .notReady
    var bannerText: String = "⚠ 尚未開始偵測，不會保護你，無法確認前方是否安全"
    var nearestArrow: String = "—"
    var nearestTitle: String = "尚未開始"
    var nearestDistance: String = ""
    var nearestSub: String = "未偵測，不會警告。按下方啟動鏡頭。"
    var gateReady: Bool = false
    var modeLabel: String = "待機"

    var bannerColor: Color {
        switch level {
        case .notReady: return Color(red: 0.49, green: 0.58, blue: 0.66)
        case .degraded, .caution: return Color(red: 1.0, green: 0.77, blue: 0.19)
        case .clear: return Color(red: 0.20, green: 0.88, blue: 0.48)
        case .danger: return Color(red: 1.0, green: 0.32, blue: 0.28)
        }
    }
}

/// 降級原因封閉 id 集合（Q5）：所有產出點（publish
/// 明示 id、其餘路徑由 classify 由文案歸類）只能用
/// 本集合，DTO/ContentView/PiP 以 id 判讀、不再
/// 從文案反推。新增降級成因須先在此加 id。
enum DegradedReasonID: String, CaseIterable, Equatable {
    case dualChannelOff   // 聲音與震動皆不可用
    case frozen           // 結果凍結/過期/推論卡死
    case blindZone        // 近距離盲區過大
    case coverageFar      // 幾何覆蓋不到 6m（低高度等）
    case nearLateralBlind // 近距離左右視野不足
    case tiltPaused       // 傾角/側傾暫停
    case depthNotLoaded
    case depthStale       // 深度資料未更新
    case depthScanUnevaluable
    case laneCoverage     // 分車道/分帶深度覆蓋不足
    case saturated        // 障礙飽和/截斷/近距飽和
    case dropOff
    case blocksAhead
    case coastUncertain
    case provisionalConfirm
    case poseChanged
    case yawUnmeasured    // 含轉向中
    case fovUnknown       // 含校準 FOV 不符
    case cameraNotReady
    case invalidNumeric
    case quality          // 太暗/過曝等影像品質
    case fpsSlow
    case thermal
    case muted
    case soundOff         // 含聲音通道不可用
    case vibrationOff     // 含震動不可用
    case depthOff
    case modelSwap
    case notRunning       // 未開始/不在前景/已暫停
    case starting
    case arWall
    case relativeDepth    // 相對深度永遠降級（常駐，靠後）
    case uncalibrated     // 未捲尺校準（常駐，靠後）
    case other

    /// 排序權重（小者先）：雙通道關/凍結/盲區/覆蓋
    /// 不足優先，常駐相對深度/未校準靠後（Q5）。
    var severity: Int {
        switch self {
        case .dualChannelOff: return 0
        case .frozen: return 1
        case .blindZone: return 2
        case .coverageFar: return 3
        case .nearLateralBlind: return 4
        case .tiltPaused: return 5
        case .depthNotLoaded, .depthStale,
             .depthScanUnevaluable: return 6
        case .laneCoverage: return 7
        case .saturated: return 8
        case .dropOff: return 9
        case .blocksAhead: return 10
        case .cameraNotReady: return 11
        case .poseChanged: return 12
        case .yawUnmeasured: return 13
        case .fovUnknown: return 14
        case .invalidNumeric: return 15
        case .coastUncertain, .provisionalConfirm:
            return 16
        case .quality: return 17
        case .fpsSlow: return 18
        case .thermal: return 19
        case .muted: return 20
        case .soundOff: return 21
        case .vibrationOff: return 22
        case .depthOff: return 23
        case .modelSwap: return 24
        case .notRunning: return 25
        case .starting: return 26
        case .arWall: return 27
        case .relativeDepth: return 28
        case .uncalibrated: return 29
        case .other: return 30
        }
    }
    /// 短詞（pill/banner/VO 共用，完整覆蓋每個 id）。
    var short: String {
        switch self {
        case .dualChannelOff: return "雙通道關"
        case .frozen: return "結果凍結"
        case .blindZone: return "盲區過大"
        case .coverageFar: return "覆蓋不足"
        case .nearLateralBlind: return "左右視野不足"
        case .tiltPaused: return "角度暫停"
        case .depthNotLoaded: return "深度未載入"
        case .depthStale: return "深度未更新"
        case .depthScanUnevaluable: return "深度掃描不可評估"
        case .laneCoverage: return "車道覆蓋不足"
        case .saturated: return "障礙飽和"
        case .dropOff: return "落差不可評估"
        case .blocksAhead: return "前方阻擋"
        case .coastUncertain: return "目標漏偵測"
        case .provisionalConfirm: return "新障礙確認中"
        case .poseChanged: return "姿態變化中"
        case .yawUnmeasured: return "轉向未量測"
        case .fovUnknown: return "視野角未確認"
        case .cameraNotReady: return "相機未就緒"
        case .invalidNumeric: return "數值異常"
        case .quality: return "影像品質不足"
        case .fpsSlow: return "辨識過慢"
        case .thermal: return "裝置過熱"
        case .muted: return "靜音中"
        case .soundOff: return "聲音不可用"
        case .vibrationOff: return "震動不可用"
        case .depthOff: return "深度已關閉"
        case .modelSwap: return "模型切換中"
        case .notRunning: return "未偵測"
        case .starting: return "啟動中"
        case .arWall: return "牆面模式"
        case .relativeDepth: return "相對深度"
        case .uncalibrated: return "未校準"
        case .other: return "未全覆蓋"
        }
    }
}

/// 結構化降級項目（Q5 單一真相）：publish 內同 id
/// 只進一次（多文案合併 text），依 severity 排序。
struct DegradedReasonItem: Equatable {
    var id: DegradedReasonID
    var severity: Int { id.severity }
    var short: String
    var text: String
    var blocksDirection: Bool
}

/// 降級項目組裝器：同 id 去重合併、severity 排序。
struct DegradedReasonBuilder {
    private(set) var items: [DegradedReasonItem] = []
    mutating func add(_ id: DegradedReasonID, _ text: String,
                      blocksDirection: Bool = false,
                      short: String? = nil) {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let i = items.firstIndex(where: { $0.id == id }) {
            if !items[i].text.contains(trimmed) {
                items[i].text += "；" + trimmed
            }
            items[i].blocksDirection =
                items[i].blocksDirection || blocksDirection
            return
        }
        items.append(DegradedReasonItem(
            id: id, short: short ?? id.short,
            text: trimmed, blocksDirection: blocksDirection))
    }
    var sorted: [DegradedReasonItem] {
        items.enumerated().sorted {
            $0.element.severity != $1.element.severity
                ? $0.element.severity < $1.element.severity
                : $0.offset < $1.offset
        }.map(\.element)
    }
    var texts: [String] { sorted.map(\.text) }
    var directionBlockedTexts: [String] {
        sorted.filter(\.blocksDirection).map(\.text)
    }
    var isEmpty: Bool { items.isEmpty }
}

/// 文案→id 歸類（publish 以外路徑的結構化同步）：
/// 關鍵詞對照封閉集合，未命中歸 other（short 仍有
/// 值，不靜默丟棄）。publish 本體明示 id，不靠此。
enum DegradedReasonClassifier {
    static func id(for text: String) -> DegradedReasonID {
        let rules: [(DegradedReasonID, [String])] = [
            (.dualChannelOff, ["聲音與震動皆", "雙通道",
                               "零警告通道"]),
            (.frozen, ["凍結", "已過期", "推論卡死",
                       "偵測中斷", "結果未更新"]),
            (.laneCoverage, ["深度覆蓋不足", "車道覆蓋",
                             "分帶覆蓋"]),
            (.nearLateralBlind, ["左右視野"]),
            (.coverageFar, ["覆蓋不足", "可評估距離",
                            "無法覆蓋", "未全覆蓋",
                            "no-green", "不會給綠"]),
            (.blindZone, ["盲區"]),
            (.tiltPaused, ["角度太", "側傾", "後仰",
                           "角度在邊界", "警告暫停"]),
            (.depthNotLoaded, ["深度模型未載入"]),
            (.depthStale, ["深度資料更新中", "深度資料未更新"]),
            (.depthScanUnevaluable, ["未知障礙掃描無法評估"]),
            (.saturated, ["過多或近距", "飽和", "未列入"]),
            (.dropOff, ["落差"]),
            (.blocksAhead, ["前方阻擋"]),
            (.coastUncertain, ["漏偵測且無實測"]),
            (.provisionalConfirm, ["確認中，保守停下"]),
            (.poseChanged, ["姿態變化"]),
            (.yawUnmeasured, ["轉向未量測", "轉向中"]),
            (.fovUnknown, ["視野角", "校準視野角"]),
            (.cameraNotReady, ["相機串流", "相機中斷",
                               "陀螺儀"]),
            (.invalidNumeric, ["數值異常"]),
            (.quality, ["太暗", "過曝", "影像"]),
            (.fpsSlow, ["辨識速度過慢", "幀率"]),
            (.thermal, ["過熱"]),
            (.muted, ["靜音中"]),
            (.soundOff, ["警告聲音已關閉", "警告聲音不可用",
                         "聲音通道"]),
            (.vibrationOff, ["震動已關閉", "震動不可用"]),
            (.depthOff, ["深度輔助已關閉"]),
            (.modelSwap, ["模型切換"]),
            (.arWall, ["ARKit"]),
            (.starting, ["啟動中", "等待第一幀"]),
            (.notRunning, ["尚未開始", "不在前景",
                           "已切出", "偵測已暫停",
                           "未啟動"]),
            (.relativeDepth, ["相對深度", "地面錨定"]),
            (.uncalibrated, ["未捲尺校準", "未校準",
                             "距離僅供參考",
                             "校準宣稱"]),
        ]
        for (id, keys) in rules
        where keys.contains(where: { text.contains($0) }) {
            return id
        }
        return .other
    }
    static func items(
        texts: [String],
        directionBlockedTexts: [String])
        -> [DegradedReasonItem] {
        var builder = DegradedReasonBuilder()
        for text in texts {
            builder.add(
                id(for: text), text,
                blocksDirection: directionBlockedTexts
                    .contains(text)
                    || text.contains("不給閃避方向")
                    || text.contains("不給方向"))
        }
        // directionBlocked 中未進 degraded 的項目
        // （如未校準擋方向）亦結構化呈現，不遺失。
        for text in directionBlockedTexts
        where !texts.contains(text) {
            builder.add(id(for: text), text,
                        blocksDirection: true)
        }
        return builder.sorted
    }
}

/// Howard 定案不顯示不計數的降級項（顯示層單一
/// predicate，ContentView/PiP/VO 共用，JS 鏡像
/// bridge.js hiddenDegradedSegment）：聲音0、幾何與
/// 深度不一致、框底裁切、落差無法評估、障礙物過多
/// （含飽和變體文案：寬塊被拒/近距深度飽和/障礙
/// 飽和短詞）。只濾顯示組裝點——degraded/
/// directionBlocked/DTO 本體與安全閘門判斷一律讀
/// 未濾來源，不因不顯示而放行或假綠。音量過低
/// （非 0）不在針內，照常顯示計數。
enum HiddenDegradedDisplay {
    static let needles = ["音量為 0", "警告聲聽不到",
        "幾何與深度不一致", "框底裁切", "落差",
        "障礙物過多", "前方寬塊阻擋被拒絕判讀",
        "近距深度飽和", "障礙飽和", "部分可能未列入"]

    static func isHiddenSegment(_ segment: String) -> Bool {
        needles.contains { segment.contains($0) }
    }

    /// 切段濾：以 ·/；/; 切段，隱藏段移除、其餘段
    /// 保留（混合文案不整條吞掉）；無隱藏段原樣回傳。
    static func visibleText(_ text: String) -> String {
        let segments = text
            .split(whereSeparator: { "·；;".contains($0) })
            .map {
                $0.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        guard segments.contains(where: isHiddenSegment)
        else { return text }
        let kept = segments.filter { !isHiddenSegment($0) }
        return kept.joined(
            separator: text.contains("·") ? " · " : "；")
    }

    static func visibleTexts(_ texts: [String]) -> [String] {
        texts.map(visibleText).filter { !$0.isEmpty }
    }

    /// VO 短句類別（視覺不顯示、VO 不可全刪）：
    /// 幾何不一致無短句（刪除不替代）；其餘四類各
    /// 一短句。類別集合供播報 key 用——同類文案
    /// 變體互換不重播，首次出現才播。
    enum VoiceOverCategory: String, CaseIterable {
        case volumeZero, boxBottomClipped, dropOff, saturated
    }

    static func voiceOverCategories(
        texts: [String], boxBottomClipped: Bool)
        -> Set<VoiceOverCategory> {
        var out: Set<VoiceOverCategory> = []
        for text in texts {
            if text.contains("音量為 0")
                || text.contains("警告聲聽不到") {
                out.insert(.volumeZero)
            }
            if text.contains("框底裁切") {
                out.insert(.boxBottomClipped)
            }
            if text.contains("落差") {
                out.insert(.dropOff)
            }
            if text.contains("障礙物過多")
                || text.contains("前方寬塊阻擋被拒絕判讀")
                || text.contains("近距深度飽和")
                || text.contains("障礙飽和")
                || text.contains("部分可能未列入") {
                out.insert(.saturated)
            }
        }
        if boxBottomClipped {
            out.insert(.boxBottomClipped)
        }
        return out
    }

    /// VO 短句（固定順序去重）：框底已顯示太近盲區
    /// 時不重複「已很近」。
    static func voiceOverShortSentences(
        categories: Set<VoiceOverCategory>,
        alreadyTooCloseBlind: Bool) -> [String] {
        var out: [String] = []
        if categories.contains(.volumeZero) {
            out.append("音量為0，警告聲聽不到，請調高音量")
        }
        if categories.contains(.boxBottomClipped),
           !alreadyTooCloseBlind {
            out.append("已很近，距離可能更近")
        }
        if categories.contains(.dropOff) {
            out.append("落差可能漏檢，不給閃避方向，請停下確認地面")
        }
        if categories.contains(.saturated) {
            out.append("可能還有未列入障礙，不給閃避方向，請停下確認")
        }
        return out
    }
}

/// 覆蓋評估單一真相（Q5）：publish 每幀組裝，
/// publish 綠色、PiP 藍帶欄位、WebBridge DTO
/// （bev.coverageReady/maxCoveredM）、JS（經 DTO）
/// 共用同一份。車路（RoadAhead）永不進本評估、
/// 不讀 bev.rangeM=10 判 6m 覆蓋。
/// coverageReady 語意（主/PiP/JS 同 predicate）：
/// 幾何 1.2–6m 全平面 ±0.6m 覆蓋＋深度分帶無
/// 結構性破洞＋本幀 degraded 空；消費端另須
/// 新鮮（stateAge≤700ms、isRunning、gateReady）
/// 才可畫實心藍帶/給綠（coverageReadyNow）。
/// 障礙存在（caution/danger）不影響 coverageReady：
/// 覆蓋完整時藍帶照畫，障礙以標記中斷呈現。
struct CoverageAssessment: Equatable {
    var geometry = GroundGeometry.CoverageAssessment()
    var depthBands: [DepthEstimator.DepthCoverageBand] = []
    var maxContinuousUnknownM: Double = 0
    var maxContinuousUnknownLane: String? = nil
    var coverageReady: Bool = false
    var degraded: [DegradedReasonItem] = []
    var directionBlocked: [DegradedReasonItem] = []
    /// shadow 記帳：backend×tilt 分佈進 log 用。
    var depthBackendName: String = "none"
    var tiltDeg: Double = 0
    var assessedAtUptime: TimeInterval = 0

    var geometryCovered3m: Bool { geometry.geometryCovered3m }
    var geometryCovered6m: Bool { geometry.geometryCovered6m }
    var maxEvaluableGroundM: Double {
        geometry.maxEvaluableGroundM
    }
    /// 中央車道深度分帶連續無破洞的最遠距離
    /// （無分帶資料回 0，不假裝已覆蓋）。
    var centerDepthCoveredThroughM: Double {
        let center = depthBands.filter { $0.lane == "center" }
            .sorted { $0.nearM < $1.nearM }
        guard center.count == 3 else { return 0 }
        var through = 0.0
        for band in center {
            if band.isStructuralHole { break }
            through = band.farM
        }
        return through
    }
    /// bev.maxCoveredM：幾何與中央深度分帶連續
    /// 覆蓋取小者（完整時 6）。
    var maxCoveredM: Double {
        min(maxEvaluableGroundM, centerDepthCoveredThroughM)
    }
    /// 結構性破洞清單（哪帶哪側不足，文案用）。
    var structuralHoles:
        [DepthEstimator.DepthCoverageBand] {
        depthBands.filter(\.isStructuralHole)
    }
    /// 方向分級（Q5）：目標＋閃避驗證平面
    /// （target+1m 穿越平面）在 maxEvaluableGroundM
    /// 內、且該側幾何覆蓋通過、且中央深度分帶
    /// 覆蓋到驗證平面時，覆蓋因素不擋方向；
    /// 超出才擋。側車道深度破洞另由 laneBlocked
    /// 逐側擋（avoidDirection），不在此 blanket。
    func coverageBlocksDirection(targetDistM: Double?) -> Bool {
        guard let d = targetDistM, d.isFinite else {
            return !geometryCovered6m
        }
        let verifyPlane = d + 1.0
        return verifyPlane > maxEvaluableGroundM
            || verifyPlane > centerDepthCoveredThroughM
    }
}

/// P0 #5 多目標追蹤參數：進場門檻高（新 track 見
/// Detection.enterThreshold）、續命門檻低（已建立 track 以 IoU 關聯到即可，
/// 信心掉到 0.44 的行人不再立即消失）；漏偵測 coasting 顯示
/// 0.9 秒，但已確認 track 保留 2.5 秒供遮擋重現繼承歷史
/// （對齊網頁 v24 trackRetainMs=2500；顯示 coasting 不隨之拉長，
/// 保留窗內不發出舊障礙，見 coasting 迴圈年齡把關）。
private enum TrackingConfig {
    static let sustainScore: Float = 0.30
    static let iouThreshold: Double = 0.25
    static let coastSeconds: TimeInterval = 0.9
    static let retainSeconds: TimeInterval = 2.5
    /// 候選最遠保留距離（對齊 v24 distMax=10）：7–10m 目標先
    /// 建 track 累積歷史，接近時不冷啟動；警告門檻不因此放寬。
    static let maxDistanceM: Double = 10.0
    static let maxTracks = 32
    /// 距離移動平均窗長（幀）：框內深度前景中位數後再 MA 平滑；
    /// 接近方向繞過 MA（快速通道），只平滑遠離/靜止方向。
    static let distanceMAWindow = 5
    // 追蹤三層幀數（消失預測／連續觸發／消失取消）為
    // 熱更新可調參數 predictMissFrames/warningTriggerFrames/
    // warningCancelFrames（HotParameters，殼預設見
    // HotUpdater.parameterDefaults），
    // 不在此寫死；時間上限 coastSeconds 與幀數 whichever-first。
}

/// 單一障礙物的追蹤狀態：平滑/歷史只屬於這個 track，
/// 同側兩物各有自己的 track，不再共用「超類別＋左/中/右」平滑鍵互相污染。
private struct ObstacleTrack {
    var id: Int
    var superClass: SuperClass
    var fineLabel: String = ""
    var bbox: CGRect
    var smoothedDist: Double?
    var smoothedLat: Double?
    var bearing: Double
    var distHistory: [(t: TimeInterval, dist: Double)] = []
    var lastSeen: TimeInterval
    var lastObstacle: Obstacle?
    /// 框中心速度（正規化座標/秒），IoU 關聯先做運動預測。
    var velX: Double = 0
    var velY: Double = 0
    /// 框尺寸對數變化率（/秒）：接近時框變大，IoU 預測須含尺寸
    /// 變化，否則快速接近的框與舊框 IoU 驟降而斷軌（第2輪A P1-15）。
    var scaleRate: Double = 0
    /// 最近實測接近速率（m/s，0 = 無實測/未接近）：coasting 外推
    /// 用此值而非一律步速（第2輪A P0-4）。
    var lastClosingRate: Double = 0
    /// 最近等級折減係數與區間校準旗標：coasting 重算等級/區間
    /// 沿用原值，不可固定 0.85＋窄區間冒充（第2輪A P0-4）。
    var lastLevelFactor: Double = 0.85
    var lastRangeCalibrated: Bool = false
    /// 接近噪聲棘輪防護（第2輪A P1-11）：單幀大幅跳近先只採信
    /// 物理合理部分，跳近目標值存此待下一幀確認；未確認前
    /// 不讓噪聲把平滑距離棘輪式壓近。
    var pendingNearDist: Double?
    var pendingNearT: TimeInterval = 0
    /// 快速接近確認材料：原始（未平滑）距離逐幀 closing 樣本
    /// （最近 5 個）。平滑/closing 封頂分級放寬只認此中位數＋
    /// 連續幀確認，單幀跳近噪聲不放寬（見 processFrame 平滑段）。
    var lastRawDist: Double?
    var lastRawT: TimeInterval = 0
    var rawClosingSamples: [Double] = []
    /// 冷啟動（cold）判定材料（對齊 v24 gradeObstacle）：
    /// hits = 已關聯幀數（含 pending 進場確認的幀）、
    /// firstSeen/firstArea = 首次見到時刻與框面積（面積成長
    /// growing 判定）。無歷史時等級走 cold 分支以距離本身
    /// 給 provisional 等級，不等 closing/TTC 成熟才警告。
    var hits: Int = 0
    var firstSeen: TimeInterval = 0
    var firstArea: Double = 0
    /// 最後實測當下 heading：coasting lat 是該座標系，
    /// 發出時須以 Δyaw 旋轉，不可原樣沿用（轉向 P0）。
    var lastYawDeg: Double? = nil
    /// 框 Kalman（中心+log尺寸+速度）：IoU 關聯預測與消失
    /// 預測撐框的來源，取代 velX/velY/scaleRate EMA 本體
    /// （三欄保留為 Kalman 速度鏡像供 cold 成長判定）。
    var kalman: BoxKalmanFilter? = nil
    /// 警告遲滯：連續 triggerFrames 幀觸發、消失超過
    /// cancelFrames 幀取消（danger 等豁免立即觸發）。
    var hysteresis = WarningHysteresis()
    /// 距離移動平均窗（遠離方向平滑用）。
    var distMA = DistanceMovingAverage(
        capacity: TrackingConfig.distanceMAWindow)
}

/// 本幀候選偵測（原始距離，未平滑），待 IoU 關聯後才進 track。
private struct TrackCandidate {
    var det: Detection
    var dist: Double?
    var lat: Double?
    var bearing: Double
    var src: String
    /// P0 #6：框底裁切（真實距離 ≤ 盲區），平滑後仍須壓上限與等級下限。
    var bottomClipped: Bool
    /// 顯示區間是否可用窄區間：距離含未校準深度成分時 false，
    /// 區間放寬到未校準誤差上界（Geometry.displayRange）。
    var rangeCalibrated: Bool
    /// 等級判定用的不確定性折減係數（未校準距離不可直接定等級）。
    /// 已扣除幾何接觸折減/融合偏近等先行保守量，總折減不疊加
    /// （第2輪A P1-16，見 processFrame 計算處）。
    var levelDistFactor: Double = 0.85
    /// 圖齡補償重算材料（第2輪A P0-1）：關聯到 track 後依運動
    /// 證據決定補償量，靜止時不以步速×圖齡把距離棘輪壓近。
    var geoDist: Double?
    var rawDepthDist: Double?
    var depthAge: TimeInterval = 0
    /// 框底可能非接地（遮擋）：距離標不確定、等級已以
    /// 保守下界折減（levelDistFactor），不可支撐綠燈。
    var possiblyNonGround: Bool = false
    /// roll 補償後接觸線中心列 v 與斜率 dv/du：框緣 lat
    /// 沿接觸線取樣，與距離同源（見 bottomEdgeEstimate）。
    var contactV: Double? = nil
    var contactSlopeDvDu: Double = 0
}

/// P0 #7 幀戳：每幀帶 PTS 與 generation 一路跟到 publish 重驗。
/// generation 在 start/stop/相機中斷起訖時 bump，推論期間發生任何
/// 一件，舊幀結果直接丟棄，不可把 clear 蓋回 notReady/新 session。
private struct FrameStamp {
    /// 發布時允許的最大幀齡；超過代表畫面已不是「現在」，fail-closed
    /// 丟棄且不更新擷取錨點，交 watchdog 降級。
    static let maxAge: TimeInterval = 0.7
    var ptsSeconds: Double        // CMSampleBuffer PTS（host clock）
    var receivedUptime: TimeInterval  // handleFrame 收到時刻（monotonic）
    /// PTS 到收到之間的佇列延遲（秒，收到當下量測，夾 0–2）。
    /// 深度 captureT 須扣此量才是擷取時刻；舊版以推論/收到
    /// 時刻蓋章，年齡低估可達 0.7 秒（第5輪P0-5）。
    var ptsDelay: TimeInterval = 0
    var generation: Int
    /// CameraSession 世代/launch epoch（第5輪整合）：同引擎
    /// generation 內相機重啟換 epoch，舊 epoch 幀 publish
    /// 時丟棄，不可把重啟前 clear 蓋回來。
    var cameraGeneration: Int = -1
    var launchEpoch: Int = -1

    /// 幀齡：PTS 年齡（含進 delegate 前的佇列）與收到後年齡取大者，
    /// 任一邊顯示過舊都算過舊；PTS 異常（無效/未來/離譜）退回收到年齡。
    func age() -> TimeInterval {
        let receivedAge = ProcessInfo.processInfo.systemUptime - receivedUptime
        guard ptsSeconds.isFinite else { return receivedAge }
        let hostNow = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let ptsAge = hostNow - ptsSeconds
        guard ptsAge >= 0, ptsAge < 60 else { return receivedAge }
        return max(receivedAge, ptsAge)
    }
}

/// 警告引擎：camera.onFrame → YOLO26n 偵測 + YOLO26n-depth（降頻）
/// → 地面幾何/深度融合 → 未知障礙層 → 單一狀態機 → 聲音/震動。
/// 版面與文案對齊網頁版原型 v24（狀態帶/BEV/巨字/三按鈕/預覽小窗）。
@MainActor
final class WarningEngine: ObservableObject {
    @Published private(set) var state = WarningState() {
        didSet {
            stateAnchorUptime = pendingStateAnchorUptime
                ?? ProcessInfo.processInfo.systemUptime
        }
    }
    /// state 年齡錨點（單調時鐘 systemUptime，非牆鐘）：publish
    /// 寫入時錨定該幀擷取時刻（pendingStateAnchorUptime，見
    /// publish），非發布當下——0.7 秒舊幀的 clear 年齡從擷取
    /// 起算，不可被發布/送出時刻洗白；其餘寫入（applyNotReady/
    /// start/stop）錨定寫入當下。bridge payload 帶此年齡給 JS
    /// 判 stale，心跳重送舊 clear 時年齡持續長大。
    private(set) var stateAnchorUptime: TimeInterval =
        ProcessInfo.processInfo.systemUptime
    /// publish 期間的擷取時刻錨點（同步寫入期間有效，defer 清除）。
    private var pendingStateAnchorUptime: TimeInterval?
    var stateAgeMs: Int {
        max(0, Int((ProcessInfo.processInfo.systemUptime
            - stateAnchorUptime) * 1000))
    }
    @Published private(set) var obstacles: [Obstacle] = []
    /// 左右側牆（深度點雲 RANSAC，5 幀中位數平滑後）。
    /// 只供顯示細線＋參考距離，不進等級/方向判定，
    /// 無牆不支撐綠燈（見 SideWallDetector）。
    @Published private(set) var sideWalls = SideWallDetector.Pair()
    /// PDR 階梯一幽靈（display-only）：離開視野障礙的
    /// 偽世界座標保留，雷達半透明顯示。永不進警告
    /// 決策/clear/閃避（見 PDR.swift 安全語意）。
    @Published private(set) var retainedGhosts: [RetainedGhost] = []
    /// PDR 引擎（motionLock 保護，motion queue 餵樣本、
    /// publish 記錄觀測）。
    nonisolated(unsafe) private var pdr = PDREngine()
    @Published private(set) var isRunning = false
    @Published private(set) var tiltDeg: Double = 0   // 無資料前不假設 90°（P0-12）
    @Published private(set) var motionReady = false
    @Published private(set) var blindZoneM: Double = 0
    @Published private(set) var detectorReady = false
    /// 辨識模型載入失敗原因（Detector 明示，UI 降級理由
    /// 併入；成功載入後 nil）。真機診斷用，不可只有
    /// 「未載入」結論。
    @Published private(set) var detectorLoadFailure: String?
    @Published private(set) var depthReady = false
    @Published private(set) var muted = false
    @Published private(set) var muteRemaining = 0
    @Published private(set) var rollDeg: Double = 0
    @Published private(set) var fps: Double = 0
    /// 網頁設定 sheet 開啟中（bridge 回報）；原生預覽小窗須壓掉，
    /// 否則浮在 sheet 之上蓋住設定且誤導即時狀態。
    @Published var webSettingsOpen = false
    /// 預覽凍結（CameraSession.onPreviewInterrupted）：true = 預覽可能
    /// 凍結在最後一幀（中斷/錯誤/啟動中/已停止），PreviewOverlay 必須
    /// 遮罩壓暗，不可冒充即時畫面。初始 true，先遮罩、串流驗證後才解除。
    @Published private(set) var previewFrozen = true
    /// 完整降級原因清單（第5輪整合，單一真相）：publish/
    /// applyNotReady/傾角暫停同步寫入，ContentView/WebBridge
    /// 只讀此陣列，不再各自從 banner/sub 反推。空 = 本幀
    /// 無降級（仍須看 level/gateReady，不單獨支撐 clear）。
    @Published private(set) var degradedReasons: [String] = [] {
        didSet { syncDegradedItemsIfNeeded() }
    }
    /// 擋閃避方向的降級子集（publish 寫入）。
    @Published private(set) var directionBlockedReasons: [String] = [] {
        didSet { syncDegradedItemsIfNeeded() }
    }
    /// 結構化降級項目（Q5，ContentView/DTO 消費）：
    /// publish 明示 id 組裝；其餘路徑寫入字串欄時
    /// 由 didSet 以 classifier 同步，兩欄同源。
    @Published private(set) var degradedReasonItems:
        [DegradedReasonItem] = []
    /// 擋方向子集（結構化）。
    var directionBlockedItems: [DegradedReasonItem] {
        degradedReasonItems.filter(\.blocksDirection)
    }
    /// 覆蓋評估單一真相（Q5，publish 每幀寫入；
    /// PiP 藍帶欄位與 WebBridge DTO 共用，見
    /// CoverageAssessment 語意註解）。
    @Published private(set) var coverageAssessment =
        CoverageAssessment()
    /// 結構化同步重入守衛（publish 明示組裝時開啟，
    /// 避免 classifier 覆寫明示 id）。
    private var syncingDegradedItems = false
    private func syncDegradedItemsIfNeeded() {
        guard !syncingDegradedItems else { return }
        degradedReasonItems = DegradedReasonClassifier.items(
            texts: degradedReasons,
            directionBlockedTexts: directionBlockedReasons)
        if !degradedReasons.isEmpty,
           coverageAssessment.coverageReady {
            coverageAssessment.coverageReady = false
            coverageAssessment.degraded = degradedReasonItems
        }
    }
    /// 明示組裝寫入（publish/傾角暫停）：字串欄與
    /// 結構化欄同源一次寫入。
    private func setDegradedItems(
        _ items: [DegradedReasonItem]) {
        syncingDegradedItems = true
        degradedReasonItems = items
        degradedReasons = items.map(\.text)
        directionBlockedReasons = items
            .filter(\.blocksDirection).map(\.text)
        syncingDegradedItems = false
    }
    /// 藍帶/綠色共用 predicate（主/PiP/DTO 同一）：
    /// 完整覆蓋＋新鮮＋degraded 空。caution/danger
    /// 障礙存在不影響（覆蓋完整仍可藍）。
    var coverageReadyNow: Bool {
        isRunning && state.gateReady && stateAgeMs <= 700
            && degradedReasons.isEmpty
            && coverageAssessment.coverageReady
    }
    /// no-green 模式（Q5 明示）：目前高度在任何
    /// 接受傾角下都無法幾何覆蓋 6m 時為 true——
    /// 永久無綠/無實心藍帶可接受，但須明示、
    /// 警告照常、方向依覆蓋分級不 blanket 擋。
    /// 門檻不寫死固定高度：以幾何評估掃傾角判定，
    /// 所需高度由俯角公式導出（見警告文案）。
    private var noGreenCacheKey: String?
    private var noGreenCacheValue = false
    var noGreenMode: Bool {
        let key = "\(phoneHeightM)|\(longEdgeFovDeg)"
            + "|\(tiltBiasDeg)|\(hardwareFovDeg ?? -1)"
            + "|\(effectiveGeometryCalibrated)"
        if key == noGreenCacheKey { return noGreenCacheValue }
        let value = computeNoGreenMode()
        noGreenCacheKey = key
        noGreenCacheValue = value
        return value
    }
    private func computeNoGreenMode() -> Bool {
        let geo = geometrySnapshot()
        var tilt = GroundGeometry.acceptedTiltRangeDeg.lowerBound
        while tilt <= GroundGeometry.acceptedTiltRangeDeg
            .upperBound {
            if geo.coverageAssessment(tiltDeg: tilt)
                .geometryCovered6m { return false }
            tilt += 2
        }
        return true
    }
    /// 設定預警文案（Q1 設定 UI 消費）：no-green
    /// 時講原因＋處置；可覆蓋時 nil。
    var heightCoverageWarningText: String? {
        guard noGreenMode else { return nil }
        let needed = GroundGeometry.coverageClaimM
            * tan(GroundGeometry.minGroundDepressionDeg
                  * .pi / 180)
        return "目前手機高度約\(String(format: "%.2f", phoneHeightM))公尺，"
            + "在任何角度都無法覆蓋前方6公尺"
            + "（6公尺地面俯角需高度至少約"
            + "\(String(format: "%.2f", needed))公尺，"
            + "實際還受視野角限制）：不會給綠燈/實心藍帶"
            + "（no-green 模式），警告照常；"
            + "請提高手機或修正高度設定"
    }
    /// 顯示中最近障礙 src 含框底裁切（publish 每幀
    /// 更新、傾角暫停/未就緒清）：視覺 sub 已濾掉
    /// 術語，VO 短句靠此旗標，不從顯示文案反推。
    private var nearestSrcBoxBottomClipped = false
    /// VO 隱藏項短句類別（未濾 degraded/direction
    /// 本體推導＋框底旗標；幾何不一致無類別不播）。
    private var voiceOverHiddenCategories:
        Set<HiddenDegradedDisplay.VoiceOverCategory> {
        HiddenDegradedDisplay.voiceOverCategories(
            texts: degradedReasons + directionBlockedReasons,
            boxBottomClipped: nearestSrcBoxBottomClipped)
    }
    /// VO 隱藏項短句（ContentView pill VO 共用）：
    /// 已顯示太近盲區時框底短句不重複。
    var voiceOverHiddenShortSentences: [String] {
        HiddenDegradedDisplay.voiceOverShortSentences(
            categories: voiceOverHiddenCategories,
            alreadyTooCloseBlind:
                state.nearestDistance.contains("太近")
                || state.nearestSub.contains("太近"))
    }
    /// VoiceOver 全文（Q5 原生側）：橫幅＋可見降級
    /// 項目＋擋方向可見短詞；定案不顯示五項不進
    /// 全文，改短句（音量0/框底/落差/過多，幾何
    /// 刪除不替代）。與 JS live region 協調：WebUI
    /// 顯示時 JS 負責播報、原生只在濾後集合或短句
    /// 類別首次出現時播（見
    /// noteAccessibilityDegradedState），不逐幀轟炸。
    var accessibilityText: String {
        let banner = HiddenDegradedDisplay
            .visibleText(state.bannerText)
        var parts = [banner.isEmpty
            ? "⚠ 無法確認前方是否安全" : banner]
        let visibleDegraded = HiddenDegradedDisplay
            .visibleTexts(degradedReasonItems.map(\.text))
        if !visibleDegraded.isEmpty {
            parts.append("降級原因："
                + visibleDegraded.joined(separator: "；"))
        }
        parts += voiceOverHiddenShortSentences
        let blocked = directionBlockedItems
        let visibleBlockedShorts = HiddenDegradedDisplay
            .visibleTexts(blocked.map(\.short))
        if !visibleBlockedShorts.isEmpty {
            parts.append("不給閃避方向："
                + visibleBlockedShorts.joined(separator: "、")
                + "，請停下確認")
        } else if !blocked.isEmpty,
                  !voiceOverHiddenCategories.contains(.dropOff),
                  !voiceOverHiddenCategories.contains(.saturated) {
            // 擋方向只剩隱藏項且短句未涵蓋不給方向
            // 語意時，泛稱補上（不露隱藏項名稱）。
            parts.append("不給閃避方向，請停下確認")
        }
        if noGreenMode {
            parts.append("目前高度無法覆蓋6公尺，"
                + "不會給綠燈，警告照常")
        }
        return parts.joined(separator: "。")
    }
    private var lastAnnouncedVisibleDegradedKey: String?
    private var lastAnnouncedVoiceOverCategories:
        Set<HiddenDegradedDisplay.VoiceOverCategory> = []
    private var lastCoverageShadowKey: String?
    private var degradedRecoveryPendingSince: Date?
    /// VO 播報節流（Q5）：播報 key 用濾後集合
    /// （可見降級 id）＋短句類別——隱藏項文案變體
    /// 互換/消失不觸發泛播報，短句類別首次出現
    /// 才播；首次進入降級不節流立即播、重複集合
    /// 合併不重播、恢復（濾後集合與類別皆空）須
    /// 穩定 0.8 秒才播（防閃爍誤報恢復）。原生不播
    /// 逐幀文案變化（距離數字等）。
    private func noteAccessibilityDegradedState() {
        let visibleKey = degradedReasonItems
            .filter {
                !HiddenDegradedDisplay
                    .visibleText($0.text).isEmpty
            }
            .map(\.id.rawValue)
            .joined(separator: ",")
        let categories = voiceOverHiddenCategories
        if !visibleKey.isEmpty || !categories.isEmpty {
            degradedRecoveryPendingSince = nil
            let newCategoryAppeared = !categories
                .isSubset(of: lastAnnouncedVoiceOverCategories)
            guard visibleKey
                    != lastAnnouncedVisibleDegradedKey
                    || newCategoryAppeared else {
                // 隱藏項消失/變體互換：更新類別基準
                // （再出現時視為首次），不泛播報。
                lastAnnouncedVoiceOverCategories = categories
                return
            }
            lastAnnouncedVisibleDegradedKey = visibleKey
            lastAnnouncedVoiceOverCategories = categories
            UIAccessibility.post(
                notification: .announcement,
                argument: accessibilityText)
        } else if lastAnnouncedVisibleDegradedKey != nil
                    || !lastAnnouncedVoiceOverCategories.isEmpty {
            let now = Date()
            if let since = degradedRecoveryPendingSince {
                if now.timeIntervalSince(since) >= 0.8 {
                    lastAnnouncedVisibleDegradedKey = nil
                    lastAnnouncedVoiceOverCategories = []
                    degradedRecoveryPendingSince = nil
                    UIAccessibility.post(
                        notification: .announcement,
                        argument: "降級已解除，偵測覆蓋恢復，"
                            + "仍請自己看路")
                }
            } else {
                degradedRecoveryPendingSince = now
            }
        }
    }
    /// Q6 ModelStore 接線：偵測運行鏡像（provider
    /// 非隔離讀取）＋服役元件回報＋deferred retry
    /// 設定（回前景由 ModelStore observer 觸發）。
    nonisolated(unsafe) private var detectionRunningMirror = false
    private func noteModelServingState() {
        let backend = depth.loadedBackend ?? depthBackend
        // bundled-only 深度（相對/DepthPro2-B）服役時
        // 下載版 depth 元件不在服役，不可消耗其 attempt。
        ModelStore.noteServingComponents(
            backend.isRelativeAnchored
                || backend.isMetricInverseDepth
                ? [.detector] : [.detector, .depth])
    }
    private func noteDetectionRunningState(_ running: Bool) {
        detectionRunningMirror = running
        ModelStore.noteDetectionRunning(running)
        noteModelServingState()
    }
    private func configureModelDeferredRetry() {
        guard let shell = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String, !shell.isEmpty else { return }
        ModelStore.configureDeferredRetry(
            shellVersion: shell,
            initialForeground: UIApplication.shared
                .applicationState == .active,
            isDetectionRunning: { [weak self] in
                self?.detectionRunningMirror ?? false
            },
            onInstalled: { [weak self] in
                // deferred 安裝成功只換指標：閒置成對
                // reload 載入確認；偵測中排隊停止後補。
                self?.reloadModelsFromStoreIfIdle()
            })
    }
    /// 首幀後啟用（ContentView onAppear 後 async
    /// 呼叫，once）：診斷快照還原、共用定位 manager、
    /// RoadAhead rate-limit 載入與授權 guidance 推導
    /// 全部在此才做，init/首幀前不碰檔案 IO 與
    /// CLLocationManager（v1.42 閃退修復）。
    func activateAfterFirstFrame() {
        guard !postFirstFrameActivated else { return }
        postFirstFrameActivated = true
        WebDiagnostics.shared.activateIfNeeded()
        SharedLocationAuthorization.shared.activateIfNeeded()
        roadAheadService.activateIfNeeded()
        if roadAheadEnabled {
            roadAheadService.refreshAuthorizationGuidance()
        }
        authorizationCoordinator.handle(
            .coldLaunch, context: authorizationContext)
        refreshAuthorizationGuidance()
        refreshAutoSpeedIdleStatusText()
    }

    /// 介面 ready（bridge ready 正向證明）或使用者
    /// 已啟動/停止偵測：開啟延後模型工作閘門
    /// （staging smoke/安裝），並在閒置時序列化
    /// 重載跑未確認元件完整 smoke 確認。偵測即將
    /// 啟動時傳 dispatchDeferredSmoke=false，只開
    /// 閘門不換模型，待停止後補 smoke（v1.42）。
    func noteInterfaceReadyForModelWork(
        dispatchDeferredSmoke: Bool = true) {
        interfaceReadyForModelWork = true
        ModelStore.allowDeferredModelWork(
            reason: "interfaceReady")
        guard dispatchDeferredSmoke,
              startupSmokeConfirmPending, !isRunning,
              !modelRetryInFlight else { return }
        dispatchModelLoad(origin: "deferredSmoke")
    }

    /// 本幀警告目標/最近障礙 id（publish 寫入；未評估/
    /// 無目標為 nil，誠實不沿用上一幀）。
    @Published private(set) var warnTargetId: String?
    @Published private(set) var nearestId: String?
    /// 最近深度圖擷取時刻（epoch 秒，publish 寫入）；
    /// depthFresh/depthAgeMs 以當下時間即時算，不存假值。
    @Published private(set) var lastDepthCaptureT: TimeInterval?
    var depthAgeMs: Int? {
        guard let t = lastDepthCaptureT else { return nil }
        let age = Date().timeIntervalSince1970 - t
        guard age >= -0.1 else { return nil }
        return max(0, Int(age * 1000))
    }
    var depthFresh: Bool {
        depthOn && (depthAgeMs.map { $0 <= 1200 } ?? false)
    }
    /// 螢幕喚醒鎖是否持有：相機運行期間停用 idle timer。
    /// 以系統實際值＋運行狀態誠實回報，不假造。
    var wakeLockHeld: Bool {
        isRunning && UIApplication.shared.isIdleTimerDisabled
    }
    /// 校準旗標彙總（WebBridge snapshot 用，唯讀誠實值）。
    /// 相對後端（V2/DA3-Small）永不成立：地面錨定不是
    /// 捲尺校準，殘留的 YOLO 校準宣稱不可在相對模式復活。
    var depthScaleCalibratedEffective: Bool {
        depthScaleCalibrated
            && depth.loadedBackend != nil
            && !(depth.loadedBackend?.isRelativeAnchored ?? true)
            && depthScaleCalibratedModelVersion == depth.modelVersion
            && depth.modelVersion != "none"
    }
    /// 相機 session 真的在跑且未中斷（非使用者意圖 isRunning）。
    /// WebUI 權限列誠實狀態（bridge 讀取）。
    var gyroFresh: Bool {
        isRunning && motionReady && motionAgeSeconds() < 1
    }
    var soundChannelReady: Bool { soundOn && sound.isReady }
    /// 聲音通道實際降級原因（ContentView instant
    /// 替身判定用：音量0 替身不進顯示、音量過低
    /// 以原文顯示計數，不與泛稱替身重複計）。
    var soundDegradationReason: String? {
        sound.degradationReason
    }
    var vibrationChannelReady: Bool { vibrationOn && haptics.isReady }
    var cameraReady: Bool {
        // 第5輪整合：併入 CameraSession readiness（合格首幀
        // 驗證）與 isReady，不只看 session.isRunning。
        isRunning && !cameraInterrupted && !previewFrozen
            && cameraReadyState && camera.isReady
    }
    /// onReadinessChanged 最近回報（合格首幀才 true）。
    @Published private(set) var cameraReadyState = false
    private(set) var cameraNotReadyReason: String?

    // MARK: - 設定（對齊網頁版設定頁，存 UserDefaults）
    // 設定驗證（第2輪A P1-17）：NaN/inf/越界值（損壞的
    // UserDefaults、bridge 未擋的傳入）一律回預設/夾範圍，
    // 不可進幾何與等級判定——NaN 比較恆 false 會靜默失效。
    // didSet 內賦值不重觸 didSet，無遞迴。
    static func sanitizedSetting(_ v: Double, _ range: ClosedRange<Double>,
                                 fallback: Double) -> Double {
        v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : fallback
    }
    @Published var phoneHeightM: Double = 1.10 {
        didSet {
            let s = Self.sanitizedSetting(phoneHeightM, 0.8...1.4, fallback: 1.10)
            if s != phoneHeightM { phoneHeightM = s }
            // 手動改高度撤銷幾何校準宣稱（GeometryConfig
            // calibrated 約定：改任一擬合輸入不可沿用舊宣稱；
            // 同值重寫不撤銷）。
            if s != oldValue, geometryCalibrated {
                geometryCalibrated = false
                geometryCalibrationRecord = nil
            }
            saveSettings(changed: s != oldValue)
        }
    }
    @Published var longEdgeFovDeg: Double = 60 {
        didSet {
            let s = Self.sanitizedSetting(longEdgeFovDeg, 40...85, fallback: 60)
            if s != longEdgeFovDeg { longEdgeFovDeg = s }
            if s != oldValue, geometryCalibrated {
                geometryCalibrated = false
                geometryCalibrationRecord = nil
            }
            saveSettings(changed: s != oldValue)
        }
    }
    /// 傾角零偏（校準擬合值，度）：接通 GeometryConfig
    /// .tiltBiasDeg（第5輪P1 死碼修復）。手動改值撤銷幾何
    /// 校準宣稱，同高度/FOV。
    @Published var tiltBiasDeg: Double = 0 {
        didSet {
            let s = Self.sanitizedSetting(tiltBiasDeg, -10...10, fallback: 0)
            if s != tiltBiasDeg { tiltBiasDeg = s }
            if s != oldValue, geometryCalibrated {
                geometryCalibrated = false
                geometryCalibrationRecord = nil
            }
            saveSettings(changed: s != oldValue)
        }
    }
    /// 地面幾何是否完成捲尺擬合＋holdout 驗證（持久化）。
    /// 只能由校準流程經 markGeometryCalibrated 宣稱；手動改
    /// phoneHeightM/longEdgeFovDeg 自動撤銷。未校準時
    /// GeometryConfig.degradedReason 非 nil、永不給綠。
    @Published private(set) var geometryCalibrated: Bool = false {
        didSet { saveSettings(changed: geometryCalibrated != oldValue) }
    }
    @Published var depthScale: Double = 1.0 {
        didSet {
            let s = Self.sanitizedSetting(depthScale, 0.5...2.0, fallback: 1.0)
            if s != depthScale { depthScale = s }
            // 手動改值撤銷校準（第3輪整合）：改了倍率就不是
            // 捲尺驗過的那個值，校準旗標與綁定模型版本一併
            // 撤銷並持久化；同值重寫（bridge 同步設定）不撤銷，
            // 否則每次同步都把校準洗掉。
            if s != oldValue,
               depthScaleCalibrated || depthScaleCalibratedModelVersion != nil {
                depthScaleCalibrated = false
                depthScaleCalibratedModelVersion = nil
            }
            saveSettings(changed: s != oldValue)
        }
    }
    /// 深度尺度是否經捲尺校準＋校準當下的模型版本（持久化，
    /// 第3輪整合）。只能由校準流程經 markDepthScaleCalibrated
    /// 宣稱，禁止由 depthScale 數值反推（scale=1 也可能校準
    /// 過、scale≠1 也可能只是手動亂填）。排深度時連同倍率經
    /// DepthEstimator.applyScaleSetting 寫入，版本與目前載入
    /// 模型不符（換模型/熱更新）宣稱自動不成立。
    @Published private(set) var depthScaleCalibrated: Bool = false {
        didSet { saveSettings(changed: depthScaleCalibrated != oldValue) }
    }
    @Published private(set) var depthScaleCalibratedModelVersion: String? {
        didSet {
            saveSettings(
                changed: depthScaleCalibratedModelVersion != oldValue)
        }
    }
    /// 深度尺度校準證據（擬合點數＋holdout 誤差，與宣稱及
    /// 模型 identity 成對持久化）：無證據的舊宣稱（只有旗標
    /// ＋版本）重啟後不復活，見 init 載入與
    /// markDepthScaleCalibrated(證據版)。
    private var depthScaleCalibrationEvidence:
        (holdoutMaxErrorM: Double, holdoutDistanceM: Double,
         fitPointCount: Int)?
    @Published var walkSpeed: Double = 1.4 {
        didSet {
            let s = Self.sanitizedSetting(walkSpeed, 0.6...2.2, fallback: 1.4)
            if s != walkSpeed { walkSpeed = s }
            saveSettings(changed: s != oldValue)
        }
    }
    @Published var previewOn: Bool = true {
        didSet { saveSettings(changed: previewOn != oldValue) }
    }
    /// 效能監測顯示開關（設定內，預設開）：關閉時不取樣、
    /// payload 效能欄 null、fps 膠囊只顯示幀率一行。
    @Published var perfOn: Bool = true {
        didSet { saveSettings(changed: perfOn != oldValue) }
    }
    @Published var soundOn: Bool = true {
        didSet {
            saveSettings(changed: soundOn != oldValue)
            // 運行中切換即時生效：開啟要啟動 session（否則 degradationReason
            // 永遠「未啟動」），關閉要釋放 session 讓音樂恢復。
            guard isRunning, soundOn != oldValue else { return }
            if soundOn {
                sound.prepare()
                // 通道重開：未送達暫停/恢復訊號立即補發，
                // 不被先前嘗試的 2 秒節流擋住（第4輪C P1）。
                lastPausedSignalAttemptAt = .distantPast
                lastResumeSignalAttemptAt = .distantPast
                retryPendingPauseResumeSignals()
            } else { sound.stop(immediately: true) }  // 使用者關通道立即截斷（第5輪整合）
        }
    }
    @Published var vibrationOn: Bool = true {
        didSet {
            saveSettings(changed: vibrationOn != oldValue)
            // 運行中切換即時生效（第4輪C P0-1，比照 soundOn）：
            // 開啟立即 prepare（舊版等 watchdog 10 秒重試才
            // 啟動，期間震動假不可用）；關閉立即 stop 停
            // engine 與自癒（舊版從未接線 haptics.stop，
            // 關閉後 engine 仍在背景自癒重建）。stop 對在播
            // 暫停訊號延遲 teardown，不截斷（Haptics 內把關）。
            guard isRunning, vibrationOn != oldValue else { return }
            if vibrationOn {
                haptics.prepare()
                lastPausedSignalAttemptAt = .distantPast
                lastResumeSignalAttemptAt = .distantPast
                retryPendingPauseResumeSignals()
            } else { haptics.stop(immediately: true) }  // 使用者關通道立即截斷（第5輪整合）
        }
    }
    @Published var depthOn: Bool = true {
        didSet { saveSettings(changed: depthOn != oldValue) }
    }
    /// PiP 視訊預覽＋背景偵測開關（預設關、UserDefaults 持久化）。
    /// 誠實邊界：開啟且偵測中時啟用多工相機、attach PiP
    /// preview layer 並武裝浮窗；切背景時浮窗已武裝/顯示且
    /// 多工相機啟用成功，偵測才在背景繼續（耗電較高），
    /// 任一條件不成立（不支援多工相機/未武裝/浮窗被收起或
    /// 失敗）一律照舊暫停並誠實標示，不假裝背景保護。
    /// 背景不可新啟動偵測，只能延續前景已啟動且 PiP 武裝者
    /// （start 前景閘保留）。偵測運行中切換不即時切多工相機
    /// 旗標——運行中切旗標須 stop->set->relaunch 停串流，
    /// 真機表現為開 PiP 即凍結；運行中開啟只武裝浮窗（暫停
    /// 卡片），多工啟用延至下次 start 前套用，本輪切背景
    /// 照舊暫停，文案明示；運行中關閉立即解除武裝收窗，
    /// 旗標停用延至停止/下次 start 前（資格即時撤銷，切
    /// 背景照舊暫停，fail-closed 不放寬）。未偵測時開啟於
    /// 下次啟動偵測時（start 前）啟用並武裝。
    /// didSet 不走 saveSettings 的
    /// invalidatePublishedState——PiP 開關不影響偵測判定，
    /// 不可因切換浮窗把已發布 clear 打成降級/觸發暫停訊號；
    /// 亦不 bump generation、不觸發熱更新 UI/參數切換。
    @Published var pipEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(pipEnabled, forKey: "pipEnabled")
            guard pipEnabled != oldValue else { return }
            handlePiPEnabledChanged()
        }
    }
    /// UI 綁定隔離入口：UI 以 Binding(get: pipEnabled,
    /// set: setPiPEnabled) 對接，不直接寫 $engine.pipEnabled
    /// （避免 SwiftUI 綁定寫入繞過同值殘留清理/重試武裝）。
    /// 同值呼叫亦處理殘留：關閉同值清 armed/active/failed/
    /// dismissed 殘留 phase；開啟同值且偵測中、phase idle
    /// 時補武裝（anchor 晚掛/先前延後）。
    /// ARKit 牆面實驗模式（預設關、持久化）：開啟後下次
    /// 啟動偵測改由 ARSession 持有鏡頭做 vertical
    /// planeDetection，YOLO/深度/PiP 暫停（相機獨佔，
    /// 不能並行）；<1.5m 觸發 danger 停下警告。未偵測到
    /// 平面不代表無牆，永不給綠。
    @Published var arWallEnabled: Bool = false {
        didSet { UserDefaults.standard.set(arWallEnabled, forKey: "arWallEnabled") }
    }
    /// 自動步速（GPS Doppler＋步態融合，預設關、持久化）：
    /// 開啟當下才請求定位授權；偵測期間量測步速，警告用
    /// effWalk=max(設定步速, 融合警告速度) 只提前不延後，
    /// 失效回設定步速。只取速度在本機算，不存座標/軌跡。
    @Published var autoSpeedEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoSpeedEnabled,
                                      forKey: "autoSpeedEnabled")
            guard autoSpeedEnabled != oldValue else { return }
            if autoSpeedEnabled {
                // 授權請求權集中協調者：偵測中只登記
                // pending 不跳框（與 road 同一 defer
                // 入口），閒置明確手勢才立即請求一框。
                authorizationCoordinator.handle(
                    .consumerEnabled,
                    context: authorizationContext)
                if isRunning {
                    speedFusion.start()
                } else {
                    refreshAutoSpeedIdleStatusText()
                }
            } else {
                speedFusion.stop()
                measuredSpeedMps = nil
                measuredSpeedSource = nil
                speedWarningMps = nil
                speedStatusText = "自動步速：關閉（使用設定步速）"
                if roadAheadEnabled {
                    authorizationCoordinator.handle(
                        .stateChanged,
                        context: authorizationContext)
                } else {
                    authorizationCoordinator.cancelPending()
                }
                refreshSettingsSnapshot()
            }
        }
    }
    /// 前方車路（Overpass 線上查詢，預設關、持久化）：
    /// 未偵測時開啟才立即請求定位授權；偵測中開啟只
    /// 登記待請求，停止且回前景才跳系統授權框（第28
    /// 項 display-only 隔離，授權框不暫停偵測）。
    /// 偵測中查周圍30m車行道路，
    /// 前方有車路時雷達顯示擴大到10m（僅地圖層，偵測上限仍6m，6-10m未偵測留空），無則顯示6m。
    /// display-only，不影響警告/綠燈。座標四捨五入送
    /// Overpass（主站 overpass-api.de 或備援站 z/lz4.overpass-api.de、overpass.private.coffee、ovp.dresel.systems（亞洲區，座標與 IP 可能保留 14 天）），伺服器可能記錄 IP/UA，
    /// 關閉清快取。
    @Published var roadAheadEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(roadAheadEnabled,
                                      forKey: "roadAheadEnabled")
            guard roadAheadEnabled != oldValue else { return }
            if roadAheadEnabled {
                // 偵測中不跳授權框（系統框會使 App
                // inactive、暫停偵測）：協調者只登記
                // pending，停止且前景才 redeem 請求；
                // 閒置明確手勢才立即請求一框。消費者
                // 不得自行 request。
                authorizationCoordinator.handle(
                    .consumerEnabled,
                    context: authorizationContext)
                if isRunning {
                    roadAheadService.start()
                }
            } else {
                // 只關開關才清 guidance 相關狀態；
                // 停止偵測不清（guidance 純推導）。
                roadAheadService.stop(
                    clearAuthorizationGuidance: true)
                if autoSpeedEnabled {
                    authorizationCoordinator.handle(
                        .stateChanged,
                        context: authorizationContext)
                } else {
                    authorizationCoordinator.cancelPending()
                }
            }
        }
    }
    @Published private(set) var roadAheadState = RoadAhead.State.off
    private let roadAheadService = RoadAheadService()
    /// 單一授權協調者：pending {location, motion}
    /// 集合與請求權集中於此，消費者不得自行
    /// request；偵測中只登記、停止尾段＋
    /// didBecomeActive 共用 redeem 點一次一框。
    private let authorizationCoordinator =
        AuthorizationCoordinator()
    /// 授權 guidance（純推導：center 狀態＋motion
    /// ＋開關＋pending；停止偵測不清、只關開關才
    /// 清）。ContentView 據此顯示文案/按鈕。
    @Published private(set) var authorizationGuidanceText:
        String?
    @Published private(set) var authorizationNeedsSettings =
        false
    @Published private(set) var
        authorizationNeedsMotionRequest = false
    /// 冷啟動 persisted-on＋定位未決定：明確
    /// 「授權定位」按鈕旗標（guidance 五元組消費，
    /// 不自動跳框、不要求重切開關即可脫困）。
    @Published private(set) var
        authorizationNeedsLocationRequest = false
    /// 授權健康快照（coordinator.health 發布）：
    /// sheet 狀態區一行與診斷 log 消費；refresh
    /// 時以同一 context 推導，nil = 尚未首次推導。
    /// start 永不被授權擋（health 欄位明示）。
    @Published private(set) var authorizationHealth:
        AuthorizationHealth?
    /// 診斷 log 閘門鍵（不含 awaiting 年齡，免
    /// 每次 refresh 年齡微變刷屏）：健康關鍵欄位
    /// 變化才記一行 coordinator.diagnosticText。
    private var lastAuthorizationHealthLogKey: String?
    /// sheet 授權健康一行（由已發布 health 推導，
    /// 不另讀系統現值）：兩開關皆關且無待請求時
    /// 仍明示定位/步態現況，不宣稱安全/會查詢。
    var authorizationHealthText: String? {
        guard let health = authorizationHealth else {
            return nil
        }
        let locationText: String
        switch health.roadAuthorizationIssue {
        case .denied: locationText = "定位未授權"
        case .restricted: locationText = "定位受限制"
        case .reducedAccuracy:
            locationText = "精確定位已關閉"
        case .notDetermined:
            locationText = "定位授權未決定"
        case nil: locationText = "定位已授權"
        }
        let motionText: String
        switch health.motionState {
        case .notDetermined: motionText = "步態授權未決定"
        case .denied, .restricted:
            motionText = "步態未授權"
        case .authorized: motionText = "步態已授權"
        case .unavailable: motionText = "步態不支援"
        }
        func kinds(_ set: Set<AuthorizationKind>) -> String {
            set.isEmpty ? "無" : set.map {
                $0 == .location ? "定位" : "步態"
            }.sorted().joined(separator: "、")
        }
        var text = "授權健康：\(locationText)；\(motionText)"
        if !health.locationServicesEnabled {
            text += "；系統定位服務已關閉"
        }
        text += "；待請求 \(kinds(health.pending))"
            + "；等待回應 \(kinds(health.awaiting))"
        return text
    }
    /// VoiceOver 授權文案：由 guidance 同一推導
    /// （deferred/denied 變體；已授權回 nil 不噪音，
    /// 授權未給絕不宣稱會查詢車路）。
    var authorizationVoiceOverText: String? {
        AuthorizationPlan.guidance(
            context: authorizationContext,
            pending: authorizationCoordinator.pending,
            awaiting: authorizationCoordinator.awaiting)
            .voiceOverText
    }
    private var authorizationContext:
        AuthorizationPlan.Context {
        AuthorizationPlan.Context(
            isDetecting: isRunning,
            appActive: UIApplication.shared
                .applicationState == .active,
            roadEnabled: roadAheadEnabled,
            autoSpeedEnabled: autoSpeedEnabled,
            locationIssue: SharedLocationAuthorization
                .shared.state.issue,
            motionState: speedFusion.motionAuthorizationState,
            motionIssue: speedFusion.motionIssue,
            // guidance/VO 直接推導亦須帶現值（不可靠
            // Context 預設 true/false）：服務全域關閉
            // 才走設定引導不立授權鈕、probe 失敗才
            // 恢復「授權步態」重試鈕。協調者 normalized
            // 以同源現值覆寫，兩路一致不漂移。
            locationServicesEnabled:
                SharedLocationAuthorization.shared
                    .locationServicesEnabled,
            motionProbeFailed:
                authorizationCoordinator.motionProbeFailed)
    }

    /// 重推導 guidance 並同步 road deferred 旗標
    /// （pending 含 location 時 road 文案明示待
    /// 停止後請求）。協調者 onChange、授權廣播、
    /// motion 狀態變化共用；MainActor 同步。
    private func refreshAuthorizationGuidance() {
        // 首幀前不推導：authorizationContext 會建立
        // CLLocationManager、健康 log 會觸發
        // WebDiagnostics 快照還原，皆延後到
        // activateAfterFirstFrame 統一執行（v1.42）。
        guard postFirstFrameActivated else { return }
        let context = authorizationContext
        authorizationCoordinator.prune(context: context)
        let guidance = AuthorizationPlan.guidance(
            context: context,
            pending: authorizationCoordinator.pending,
            awaiting: authorizationCoordinator.awaiting)
        if authorizationGuidanceText != guidance.text {
            authorizationGuidanceText = guidance.text
        }
        if authorizationNeedsSettings
            != guidance.needsSettings {
            authorizationNeedsSettings =
                guidance.needsSettings
        }
        if authorizationNeedsMotionRequest
            != guidance.needsMotionRequest {
            authorizationNeedsMotionRequest =
                guidance.needsMotionRequest
        }
        if authorizationNeedsLocationRequest
            != guidance.needsLocationRequest {
            authorizationNeedsLocationRequest =
                guidance.needsLocationRequest
        }
        // 健康快照同 context 發布（sheet 一行消費）；
        // 關鍵欄位變化才進診斷 log（不含座標，年齡
        // 不入閘門鍵免刷屏），log 行由 coordinator
        // diagnosticText 組裝（pending/awaiting/
        // epoch/服務現值）。
        let health = authorizationCoordinator.health(
            context: context)
        if authorizationHealth != health {
            authorizationHealth = health
        }
        let healthLogKey =
            "\(String(describing: health.roadAuthorizationIssue))"
            + "|\(health.motionState)"
            + "|\(health.locationServicesEnabled)"
            + "|\(health.pending.map { "\($0)" }.sorted())"
            + "|\(health.awaiting.map { "\($0)" }.sorted())"
            + "|\(health.needsSettings)"
            + "|\(health.needsMotionRequest)"
            + "|\(health.needsLocationRequest)"
        if healthLogKey != lastAuthorizationHealthLogKey {
            lastAuthorizationHealthLogKey = healthLogKey
            WebDiagnostics.shared.log(
                authorizationCoordinator.diagnosticText(
                    context: context))
        }
        if roadAheadEnabled {
            if authorizationCoordinator.pending
                .contains(.location) {
                roadAheadService.deferAuthorizationRequest()
            } else {
                roadAheadService
                    .noteAuthorizationRequestIssued()
            }
        }
    }

    /// 兌現延後授權請求：停止偵測尾段＋回前景
    /// （didBecomeActive）共用 redeem 點，未偵測＋
    /// 前景才跳一框；偵測中/背景保留 pending。
    private func redeemAuthorizationIfIdle() {
        authorizationCoordinator.handle(
            .idleRedeem, context: authorizationContext)
    }

    /// 「授權步態」明確按鈕：冷啟動 persisted-on＋
    /// motion notDetermined 打破跨 session 迴圈；
    /// 偵測中按只登記 pending 不跳框。
    func requestMotionAuthorizationFromUser() {
        authorizationCoordinator.handle(
            .explicitMotionRequest,
            context: authorizationContext)
    }

    /// 「授權定位」明確按鈕：冷啟動 persisted-on＋
    /// 定位未決定時脫困入口，只送 explicit trigger
    /// 給協調者（偵測中/背景/awaiting 中只登記
    /// pending 不跳框，single-flight 同一閘門）；
    /// 冷啟動本身不自動跳框。
    func requestLocationAuthorizationFromUser() {
        authorizationCoordinator
            .requestLocationAuthorizationFromUser(
                context: authorizationContext)
    }

    /// guidance 設定按鈕：開系統設定（定位/精確
    /// 位置/健身與運動皆在此調整）。
    func openAuthorizationSettings() {
        guard let url = URL(
            string: UIApplication.openSettingsURLString)
        else { return }
        UIApplication.shared.open(url)
    }

    /// auto-speed 閒置/冷啟動文案由 guidance 推導，
    /// 不寫死「偵測啟動後量測」掩蓋授權問題。
    private func refreshAutoSpeedIdleStatusText() {
        guard autoSpeedEnabled, !isRunning else { return }
        speedStatusText = authorizationGuidanceText.map {
            "自動步速：\($0)"
        } ?? "自動步速：偵測啟動後量測（GPS＋步態）"
    }
    @Published private(set) var speedStatusText =
        "自動步速：關閉（使用設定步速）"
    @Published private(set) var measuredSpeedMps: Double?
    @Published private(set) var measuredSpeedSource: String?
    private var speedWarningMps: Double?
    private var speedEstimateUptime: TimeInterval = -1e9
    private let speedFusion = SpeedFusionProvider()
    /// 警告用有效步速：融合只能抬升、不能壓低（fail-safe）。
    var effectiveWalkSpeed: Double {
        guard autoSpeedEnabled, let w = speedWarningMps,
              ProcessInfo.processInfo.systemUptime
                - speedEstimateUptime <= 4.0 else { return walkSpeed }
        return min(max(walkSpeed, w), 2.6)
    }
    /// 主介面步速顯示（WebBridge 快照）：自動步速開啟、偵測中
    /// 且量測新鮮（≤4 秒，與 effectiveWalkSpeed 同窗）才回量測值
    /// 與來源（gps/pedometer/stationary）；否則回 nil，JS 顯示
    /// 設定步速並標「設定」，不把設定值冒充量測。
    var displayWalkSpeed: (mps: Double?, source: String) {
        guard autoSpeedEnabled, isRunning, let m = measuredSpeedMps,
              m.isFinite,
              ProcessInfo.processInfo.systemUptime
                - speedEstimateUptime <= 4.0 else {
            return (nil, autoSpeedEnabled && isRunning
                    ? "waiting" : "setting")
        }
        let src = ["gps", "pedometer", "stationary"]
            .contains(measuredSpeedSource ?? "")
            ? measuredSpeedSource! : "measured"
        return (min(max(m, 0), 6.0), src)
    }
    /// 深度模型選擇（並存切換、持久化）：預設 YOLO26n-depth
    /// （metric、含下載版）；DepthAnythingV2 與 DA3-Small
    /// 為相對深度經地面錨定、永遠降級、不可宣稱校準。
    /// 偵測中切換下次啟動生效，閒置立即重載。舊模型不刪、
    /// 隨時切回。
    @Published var depthBackend: DepthEstimator.Backend = .yolo26Depth {
        didSet {
            UserDefaults.standard.set(depthBackend.rawValue,
                                      forKey: "depthBackend")
            guard depthBackend != oldValue else { return }
            noteModelServingState()
            guard !isRunning else { return }
            reloadModelsFromStoreIfIdle()
        }
    }
    @Published private(set) var arWallStatusText = "牆面輔助：關閉（不偵測牆面）"
    @Published private(set) var arWallDistanceM: Double?
    /// ARKit 模式新鮮度（遮罩解除用）：最近一筆 ARFrame 讀數
    /// 時刻（單調時鐘）與該筆 tracking 是否 normal。ARKit
    /// 模式不啟動 AVCapture，cameraReady 永遠 false，遮罩
    /// 不可以它為解除條件（確定性死鎖）；改以 ARSession
    /// 運行＋最近讀數為新鮮定義。gateReady 仍恆 false，
    /// 永不給綠語意不變。
    @Published private(set) var arWallTrackingNormal = false
    @Published private(set) var arWallLastReadingUptime: TimeInterval?
    /// 本輪 session 是否由 ARKit 持有鏡頭（start 時捕捉、
    /// stop 清除）。不可讀即時開關 arWallEnabled：運行中
    /// 切換開關只影響下次啟動，若遮罩/讀數改查開關，
    /// 非 ARKit 運行中開開關會等永遠不會來的 AR 讀數、
    /// ARKit 運行中關開關會等永遠不會來的 cameraReady，
    /// 兩者皆重現遮罩死鎖。
    @Published private(set) var arWallSessionActive = false
    var arWallModeActive: Bool { isRunning && arWallSessionActive }
    var arWallReadingFresh: Bool {
        guard arWallModeActive, arWall.isRunning,
              let t = arWallLastReadingUptime else { return false }
        let age = ProcessInfo.processInfo.systemUptime - t
        return age >= 0 && age < 1.2
    }
    private let arWall = ARKitWallDetector()
    private var arWallDangerActive = false
    func setPiPEnabled(_ enabled: Bool) {
        if enabled == pipEnabled {
            if enabled {
                // 同值開啟亦補齊多工相機/preview attach 與武裝
                // （anchor 晚掛/回前景收窗後待重武裝）；failed/
                // dismissed 降級保留期由 armPiPIfEnabled 把關。
                if isRunning { armPiPIfEnabled() }
            } else if pipPhase != .idle || pipFailureReason != nil {
                forceClearPiPState()
            }
            return
        }
        pipEnabled = enabled   // didSet 持久化＋武裝/解除
    }
    /// PiP 浮窗階段（UI 狀態文案與 anchor chip 顯示的單一真相）：
    /// idle 未武裝、armed 已武裝待切背景、active 浮窗顯示中
    /// （背景續跑或暫停卡片，依 pipBackgroundContinuationActive
    /// 與 isRunning 區分）、failed 浮起失敗、dismissed 使用者收起。
    /// failed/dismissed 保留到下次啟動/切換開關，讓使用者回
    /// 前景看得到降級結果，不被回前景自動洗成正常。
    enum PiPPhase: Equatable {
        case idle, armed, active, failed, dismissed
    }
    @Published private(set) var pipPhase: PiPPhase = .idle
    @Published private(set) var pipFailureReason: String?
    /// 系統 isPictureInPicturePossible 最近回報（possibleChanged
    /// 事件，generation 驗證後才寫入）；nil = 尚未回報，
    /// 文案不可宣稱一定浮得起。false 只標待驗證（初值可能
    /// 先 false 後 true），不立即 failed；背景 silent
    /// no-start 由 watchdog 期限後才判 failed。
    @Published private(set) var pipPossible: Bool?
    /// 現行武裝的 PiP generation 身分：事件 generation 不符
    /// 一律忽略，舊事件不殺新武裝、不偽造 active。
    private var pipGeneration: Int?
    /// disarm 非同步收尾中（stopping/released 待 disarmed
    /// 事件）的舊 generation：事件驗證接受此號的
    /// stopped/failed/disarmed，舊於此號者一律丟棄。
    private var pipRetiringGeneration: Int?
    /// disarming 期間排隊的補武裝意圖：arm/anchorHosted 回
    /// .disarming 時記下，收到 disarmed 且開關仍開、偵測
    /// 仍在跑、非背景時才重 arm；關開關/手動停止/回前景
    /// 未偵測/failed/dismissed 降級時清除，不自動重浮。
    private var pipPendingRearm = false
    /// 本次 armed 是 suspend 切背景專用（偵測已暫停、等系統
    /// 浮起）；false 的 armed＋未偵測＝洩漏，切背景前清理，
    /// 未偵測不浮窗。
    private var pipArmedForBackgroundSuspend = false
    /// 多工相機支援/啟用結果（setMultitaskingCameraAccess
    /// 回報）：nil = 尚未嘗試（未武裝過），false = 此裝置/
    /// session 不支援或啟用失敗（誠實降級：切背景暫停、
    /// 浮窗只顯示暫停卡片），true = 已啟用成功。保留最近
    /// 結果供 pipStatusText，未偵測時亦能明示降級。
    @Published private(set) var pipMultitaskingCameraSupported: Bool?
    /// 本輪偵測是否已啟用多工相機（prepare 成功才 true，
    /// stop/關開關 teardown 清除）；與 supported 分開，
    /// 停止後 supported 保留、active 必須為 false。
    private var pipMultitaskingCameraActive = false
    /// 多工相機啟用確認中（setMultitaskingCameraAccess
    /// 非同步 completion 未回）：確認前資格不成立，切背景
    /// 照舊 suspend，文案明示確認中不假承諾續跑。
    private var pipMultitaskingEnablePending = false
    /// 運行中開啟 PiP：多工旗標未即時切換，延至下次 start
    /// 前套用（本輪無背景續跑資格，文案誠實明示）。
    @Published private(set) var pipMultitaskingDeferredForNextStart = false
    /// 運行中關閉 PiP/收尾：多工旗標停用延至停止/下次
    /// start 前套用；期間資格已撤銷，切背景照舊暫停。
    private var pipMultitaskingDisableDeferred = false
    /// 多工相機支援但啟用未生效（讀回 enabled=false）：
    /// 與不支援同為誠實降級（切背景暫停），文案合併揭露。
    @Published private(set) var pipMultitaskingEnableFailed = false
    /// prepare/teardown 世代：非同步 completion 只認最新
    /// 請求，stop/關開關後的遲到回報不復活 active/attach。
    private var pipMultitaskingRequestID = 0
    /// alreadyActive 未經 started 確認的 generation：浮起/
    /// 收起進行中皆回 alreadyActive，不可直接標 active
    /// 取得背景續跑資格；started（或 willStart）確認前
    /// 資格不成立，並排 no-start watchdog 期限後判 failed。
    private var pipUnconfirmedActiveGeneration: Int?
    /// PiP preview attach 驗證結果（attachPreviewLayer
    /// completion 讀回 connection 幾何）：未驗證/驗證失敗
    /// 不給背景續跑資格，prepare/teardown/failed/
    /// dismissed 一律先清，成功 completion 才設 true。
    private var pipPreviewAttachVerified = false
    /// attach 驗證失敗有限重驗（session 未組裝/授權未決
    /// 時 connection 尚不存在）：退避 0.5→1→2→4 秒（上限）
    /// 只重 attach 不重切多工旗標，次數有界（12），上限
    /// 後維持無資格誠實降級；pipAnchorHosted 不重置預算。
    private var pipAttachRetryWork: DispatchWorkItem?
    private var pipAttachRetryAttempts = 0
    /// anchorNotReady 有限重試（anchor 晚掛/版面未定）：
    /// 不只等 pipAnchorHosted 事件；上限後停在 idle 誠實
    /// 降級，手動 arm/anchorHosted/開關切換重置次數。
    private var pipAnchorRetryWork: DispatchWorkItem?
    private var pipAnchorRetryAttempts = 0
    /// 背景續跑進行中（前景已啟動偵測、切背景時 PiP 已
    /// 武裝/顯示且多工相機啟用成功，偵測未 suspend）。
    /// 回前景/收窗/失敗/suspend/stop 清除；文案與回前景
    /// 收窗不重啟偵測的判定依據。
    @Published private(set) var pipBackgroundContinuationActive = false
    /// 背景續跑資格（單一真相）：開關開＋偵測中（只能由
    /// 前景 start 進入，背景不可新啟動）＋多工相機本輪
    /// 啟用成功＋PiP 已武裝/顯示。資格每次即時查真值，
    /// 不只信快取旗標：generation 須與 controller 現行號
    /// 一致、alreadyActive 未經 started 確認不算、armed
    /// 須 possible==true（false/nil 撤 armed 資格；active
    /// 已浮起不因 possible 變化撤）、preview attach 須
    /// 驗證通過、active 須 pip.isActive 即時為真、多工相機支援/啟用與相機 ready/未中斷/
    /// 預覽未凍結皆查 CameraSession 當下真值。任一不
    /// 成立切背景照舊 suspend，不無浮窗背景續跑。
    /// attach 驗證即時真值：快取旗標＋CameraSession 當下
    /// 逐層鏡像（isPreviewConfigurationVerified(for:)）皆
    /// 須成立。快取可能在 layer 被卸載/connection 失效後
    /// 仍為 true，資格/文案/橫幅一律查此即時值，不只信快取。
    private var pipPreviewAttachLiveVerified: Bool {
        guard pipPreviewAttachVerified, let pip else { return false }
        return camera.isPreviewConfigurationVerified(
            for: pip.previewLayer)
    }
    private var pipBackgroundContinuationEligible: Bool {
        // GPU-only 偵測（無 ANE/cpu 背景槽）不得宣稱
        // PiP 背景續跑資格：切背景 detectBatch 誠實
        // 回 nil，資格成立會無偵測續跑冒充安全。
        guard pipEnabled, isRunning,
              detector.isBackgroundDetectionAvailable,
              pipMultitaskingCameraActive,
              pipMultitaskingCameraSupported == true,
              !pipMultitaskingEnablePending,
              pipPreviewAttachLiveVerified,
              let generation = pipGeneration,
              pip?.currentGeneration == generation,
              pipUnconfirmedActiveGeneration != generation,
              camera.isMultitaskingCameraAccessSupported,
              camera.isMultitaskingCameraAccessEnabled,
              cameraReadyState, camera.isReady,
              !cameraInterrupted, !previewFrozen
        else { return false }
        switch pipPhase {
        // active 資格查 controller 即時 isActive，不只信
        // pipPhase 快取：系統已收窗/浮窗已停但 stopped 事件
        // 未到/遺失時，phase 仍 active 會無浮窗背景續跑。
        case .active: return pip?.isActive == true
        case .armed: return pipPossible == true
        case .idle, .failed, .dismissed: return false
        }
    }
    /// silent no-start watchdog：進背景後期限內無 started
    /// 事件標 failed（系統靜默不浮也要誠實降級）。
    private var pipNoStartWork: DispatchWorkItem?
    /// inactive 寬限（截圖系統畫面/控制中心一閃/來電橫幅等
    /// 短暫中斷）：willResignActive 後不立即 suspend，寬限
    /// 內回 active 即取消、偵測不中斷；逾期仍非 active 才
    /// suspend。真背景（didEnterBackground）不走寬限、立即
    /// 處理。截圖通知會延長寬限（系統截圖 UI 本身造成
    /// inactive，不應因此停偵測）。
    private var inactiveGraceWork: DispatchWorkItem?
    private var inactiveGraceGeneration = 0
    private var inactiveGraceDeadline: TimeInterval = 0
    private var inactiveGraceStartedAt: TimeInterval = 0
    static let inactiveGraceSeconds: TimeInterval = 3.0
    static let screenshotGraceSeconds: TimeInterval = 5.0
    /// anchor chip 是否須留在畫面階層（武裝/浮起中）：切背景
    /// suspend 後 isRunning=false，但 source view 不可在此時
    /// 被移除，否則系統無從浮起/還原 PiP。
    var pipArmedOrActive: Bool {
        pipPhase == .armed || pipPhase == .active
    }
    /// map consumer drop 轉換計數鍵（DTO/PiP/段丟棄）：
    /// noteMapDrop 每呼叫累計，組包/繪幀逐幀同狀態
    /// 只在 key 轉換時計一次，不逐幀灌水。WebBridge
    /// extension 同檔外存取，故 internal。
    var lastDtoRoadDropKey: String? = nil
    var lastDtoSegmentDropKey: String? = nil
    var lastPipRoadDropKey: String? = nil

    /// PiP 顯示單一推導（pill/chip/全文同源）：
    /// ContentView pill、chip 與狀態全文只消費本
    /// 結構，不各自依 phase 猜文案（舊 pill 只顯示
    /// 開/關、與 statusText 不一致）。kind 底色
    /// 等級：neutral=關閉、info=資格齊備可續跑
    /// （非安全宣稱、永不綠）、degraded=降級/未
    /// 武裝/失敗（琥珀，永不白底）、unsafe=浮窗
    /// 在但偵測已暫停（紅）。
    enum PipDisplayKind: Equatable {
        case neutral, info, degraded, unsafe
    }
    struct PipDisplayState: Equatable {
        var kind: PipDisplayKind
        var pillText: String
        var chipText: String
        var fullText: String
    }
    var pipDisplayState: PipDisplayState {
        let full = pipFullStatusText
        guard pipEnabled else {
            return PipDisplayState(
                kind: .neutral, pillText: "PiP 關",
                chipText: "PiP 關", fullText: full)
        }
        let eligible = pipBackgroundContinuationEligible
        switch pipPhase {
        case .active:
            if !isRunning {
                return PipDisplayState(
                    kind: .unsafe,
                    pillText: "PiP 浮窗中·已暫停",
                    chipText: "PiP 已暫停", fullText: full)
            }
            return eligible
                ? PipDisplayState(
                    kind: .info,
                    pillText: "PiP 浮窗中·背景續跑",
                    chipText: "PiP 續跑中", fullText: full)
                : PipDisplayState(
                    kind: .degraded,
                    pillText: "PiP 浮窗中·切背景暫停",
                    chipText: "PiP 切背景暫停",
                    fullText: full)
        case .armed:
            if !isRunning {
                return PipDisplayState(
                    kind: .degraded,
                    pillText: "PiP 已武裝·未偵測",
                    chipText: "PiP 已武裝", fullText: full)
            }
            return eligible
                ? PipDisplayState(
                    kind: .info,
                    pillText: "PiP 已武裝·切背景續跑",
                    chipText: "PiP 已武裝", fullText: full)
                : PipDisplayState(
                    kind: .degraded,
                    pillText: "PiP 已武裝·切背景暫停",
                    chipText: "PiP 切背景暫停",
                    fullText: full)
        case .failed:
            return PipDisplayState(
                kind: .degraded,
                pillText: "PiP 浮起失敗·切背景暫停",
                chipText: "PiP 失敗", fullText: full)
        case .dismissed:
            return PipDisplayState(
                kind: .degraded,
                pillText: "PiP 已收起·切背景暫停",
                chipText: "PiP 已收起", fullText: full)
        case .idle:
            return PipDisplayState(
                kind: .degraded,
                pillText: isRunning
                    ? "PiP 未武裝·切背景暫停"
                    : "PiP 開·未偵測",
                chipText: "PiP 未武裝", fullText: full)
        }
    }
    /// PiP 狀態全文（消費 pipDisplayState 單一推導，
    /// 與 pill/chip 不矛盾）。
    var pipStatusText: String { pipDisplayState.fullText }

    /// 車路 pill 單一推導（Q5，ContentView/PiP
    /// label 共用 reasons）：badgeText 帶 ⚠ 時必有
    /// 原因詞（reasons 非空），不出現「⚠ 已查詢」；
    /// level 底色等級（neutral/info/degraded/
    /// unsafe；降級/過期永不白底或綠，info 只代表
    /// 精確無降級、非安全宣稱）。優先序：授權＞
    /// 過期＞在車道＞地圖不完整＞狀態降級＞原因
    /// 短詞＞查詢中/已查詢；在車道＋不完整附加
    /// 不互斥。degraded 定義含 incompleteRelevant
    /// （可能交決策區），incompleteFar 只進
    /// sheet/診斷、不進 pill。text 為 badgeText
    /// 相容別名（Q1 既有消費）。
    struct RoadPillDisplay: Equatable {
        var badgeText: String
        var level: PipDisplayKind
        var reasons: [String]
        var fullText: String
        var text: String { badgeText }
    }
    var roadPillText: RoadPillDisplay {
        func make(_ badge: String, _ level: PipDisplayKind,
                  _ reasons: [String],
                  _ full: String) -> RoadPillDisplay {
            RoadPillDisplay(badgeText: badge, level: level,
                            reasons: reasons, fullText: full)
        }
        guard roadAheadEnabled else {
            return make("車路 關 ⚙", .neutral, [],
                "前方車路：關閉（不查詢地圖、"
                    + "不送座標，雷達顯示維持 6 公尺）")
        }
        let s = roadAheadState
        // 1) 授權優先（含未偵測時）。
        if s.authorizationIssue != nil {
            return make("⚠ 車路 開·授權 ⚙", .degraded,
                        ["授權"], s.statusText)
        }
        guard isRunning else {
            return make("車路 開·等待 ⚙", .degraded,
                        ["等待偵測"],
                "前方車路：已開啟，尚未偵測"
                    + "（目前不查詢、不送座標，雷達顯示"
                    + "維持 6 公尺；開始偵測後才定位並"
                    + "查詢地圖）")
        }
        if s.status == "off" {
            return make("車路 開·等待 ⚙", .degraded,
                        ["等待查詢"],
                "前方車路：已開啟，啟動中…"
                    + "（雷達顯示維持 6 公尺）")
        }
        let fresh = ProcessInfo.processInfo.systemUptime
            - s.updatedUptime
            <= RoadAhead.Parameters.freshnessWindowS
        let full = s.accessibilityText(
            isRunning: true,
            nowUptime: ProcessInfo.processInfo.systemUptime)
            ?? s.statusText
        // 2) 過期（在車道舊宣稱不沿用）。
        guard fresh else {
            return make("⚠ 車路 開·過期 ⚙", .degraded,
                        ["資料過期"], full)
        }
        // degraded 定義（單一處）：不精確/無法定距/
        // 精度超限/側邊/incompleteRelevant。
        // incompleteFar 不進 pill（只診斷）。
        var degradedReasons: [String] = []
        if s.incompleteRelevant {
            degradedReasons.append("地圖不完整")
        }
        if !s.precise { degradedReasons.append("定位誤差") }
        if s.distanceKind == "interval"
            || s.distanceKind == "unknown"
            || s.distanceKind == "footEdge" {
            degradedReasons.append("無法定距")
        }
        if (s.accuracyM ?? 0)
            > RoadAhead.Parameters.gpsExtendMaxAccuracyM {
            degradedReasons.append("定位精度不足")
        }
        if (s.headingAccuracyDeg ?? .infinity)
            > RoadAhead.Parameters
                .headingExtendMaxAccuracyDeg {
            degradedReasons.append("朝向誤差")
        }
        if s.sideDirection != nil {
            degradedReasons.append("側邊車路")
        }
        // 3) 在車道（＋不完整附加，不互斥）。
        if s.onRoad || s.status == "onRoad" {
            var reasons = ["在車道"]
            if s.incompleteRelevant {
                reasons.append("地圖不完整")
            }
            return make(
                "⚠ 車路 開·"
                    + reasons.joined(separator: "·")
                    + " ⚙",
                .unsafe, reasons, full)
        }
        // 4) 地圖不完整（relevant）優先於一般降級。
        if s.incompleteRelevant,
           s.status != "waiting" {
            return make("⚠ 車路 開·地圖不完整 ⚙",
                        .degraded, degradedReasons, full)
        }
        // 5) 狀態降級／原因短詞。
        switch s.status {
        case "waiting":
            let reason: String
            switch s.waitingReason {
            case "locating": reason = "定位中"
            case "querying": reason = "查詢中"
            case "backoff": reason = "退避中"
            case "poorAccuracy": reason = "定位精度不足"
            case "loadShed": reason = "降載中"
            default: reason = "等待查詢"
            }
            var reasons = degradedReasons
            if !reasons.contains(reason) {
                reasons.append(reason)
            }
            // incompleteRelevant 在 waiting 亦進 pill。
            return make(
                "⚠ 車路 開·"
                    + (s.incompleteRelevant
                        ? "地圖不完整" : reason)
                    + " ⚙",
                .degraded, reasons, full)
        case "sideRoad":
            var reasons = degradedReasons
            if !reasons.contains("側邊車路") {
                reasons.append("側邊車路")
            }
            return make("⚠ 車路 開·側邊 ⚙", .degraded,
                        reasons, full)
        case "poorGPS":
            return make("⚠ 車路 開·定位差 ⚙", .degraded,
                        degradedReasons.isEmpty
                            ? ["定位差"] : degradedReasons,
                        full)
        case "headingUnknown":
            return make("⚠ 車路 開·朝向不明 ⚙",
                        .degraded,
                        degradedReasons.isEmpty
                            ? ["朝向不明"] : degradedReasons,
                        full)
        case "error":
            return make("⚠ 車路 開·查詢失敗 ⚙",
                        .degraded,
                        degradedReasons.isEmpty
                            ? ["查詢失敗"] : degradedReasons,
                        full)
        default:  // ok / noRoad
            if !degradedReasons.isEmpty {
                return make(
                    "⚠ 車路 開·"
                        + degradedReasons[0] + " ⚙",
                    .degraded, degradedReasons, full)
            }
            // 6) 已查詢且無降級：無 ⚠（有 ⚠ 必有
            // 原因詞，不出現「⚠ 已查詢」）。
            return make("車路 開·已查詢 ⚙", .info, [],
                        full)
        }
    }

    /// PiP 狀態誠實文案核心（pipDisplayState.fullText
    /// 唯一來源）：背景續跑只在資格齊備時宣稱，
    /// 不支援多工相機/未武裝/失敗一律明示切背景
    /// 暫停；續跑耗電較高全分支揭露。
    private var pipFullStatusText: String {
        guard pipEnabled else {
            return pipMultitaskingDisableDeferred && isRunning
                ? "PiP 背景偵測：已關閉，浮窗已收起；多工相機旗標延至停止偵測後停用，本輪切背景偵測暫停"
                : "PiP 背景偵測：關閉（切背景偵測暫停，無浮窗）"
        }
        if pipMultitaskingDeferredForNextStart, isRunning {
            return "PiP 已開啟：偵測運行中不即時切換多工相機（避免串流凍結），下次啟動偵測前才啟用；本輪切背景偵測將暫停，浮窗只顯示暫停卡片"
        }
        let multitaskingUnsupported =
            pipMultitaskingCameraSupported == false
            || pipMultitaskingEnableFailed
        // 全分支依 isRunning/phase/多工支援誠實：偵測中不寫
        // 已暫停、armed 未浮不宣稱浮窗顯示中、idle 不假承諾
        // 可續跑、armed 只說嘗試浮起（系統可能不浮，未浮起
        // 即暫停，不無浮窗續跑）。
        switch pipPhase {
        case .active:
            if isRunning,
               !pipPreviewAttachLiveVerified || !cameraReady {
                return "PiP 浮窗顯示中：偵測進行中；PiP 預覽 attach 未驗證或相機未就緒，背景續跑資格不成立，切背景偵測將暫停，浮窗只顯示暫停卡片"
            }
            if pipBackgroundContinuationActive, isRunning {
                return "PiP 視訊預覽浮窗顯示中：背景偵測繼續中（相機/推論/聲震續跑，耗電較高）；收起浮窗將立即停止偵測"
            }
            return isRunning
                ? (multitaskingUnsupported
                    ? "PiP 浮窗顯示中：偵測進行中；多工相機不支援或啟用失敗，切背景偵測將暫停，浮窗只顯示暫停卡片"
                    : pipMultitaskingCameraActive
                    ? "PiP 視訊預覽浮窗顯示中：偵測進行中；切背景偵測將繼續（耗電較高），收起浮窗將停止偵測"
                    : "PiP 浮窗顯示中：偵測進行中；多工相機啟用確認中，切背景若未確認將暫停偵測")
                : "PiP 浮窗顯示中：偵測已暫停，沒有在保護你；回 App 後須手動重新啟動鏡頭"
        case .armed:
            if isRunning,
               !pipPreviewAttachLiveVerified || !cameraReady {
                return "PiP 背景偵測：已武裝，但 PiP 預覽 attach 未驗證或相機未就緒，背景續跑資格不成立；切背景偵測將暫停，浮窗只顯示暫停卡片"
            }
            if pipPossible == false {
                return isRunning
                    ? "PiP 背景偵測：已武裝，但系統目前可能不浮起浮窗（待驗證）；切背景浮窗未浮起將暫停偵測"
                    : "PiP 背景偵測：已武裝但浮窗尚未顯示，系統可能不浮起（待驗證）；偵測已暫停"
            }
            if isRunning, multitaskingUnsupported {
                return "PiP 暫停提示：已武裝；多工相機不支援或啟用失敗，切背景偵測將暫停，浮窗只顯示暫停卡片"
            }
            if isRunning, !pipMultitaskingCameraActive {
                return "PiP 背景偵測：已武裝，多工相機啟用確認中；切背景若未確認成功將暫停偵測（確認成功後續跑耗電較高）"
            }
            return isRunning
                ? "PiP 背景偵測：已武裝，切背景時浮起視訊預覽浮窗並繼續偵測（系統可能不浮、未浮起將暫停；耗電較高）"
                : "PiP 背景偵測：已武裝但浮窗尚未顯示，系統可能不浮起；偵測已暫停，沒有在保護你"
        case .failed:
            let reason = pipFailureReason.map { "（\($0)）" } ?? ""
            if isRunning, multitaskingUnsupported {
                return "PiP 浮窗未能浮起\(reason)：偵測進行中，多工相機不支援或啟用失敗，切背景將暫停且無浮窗提示"
            }
            return isRunning
                ? "PiP 浮窗未能浮起\(reason)：偵測進行中，切背景將暫停且無浮窗提示"
                : "PiP 浮窗未能浮起\(reason)：偵測已暫停，無浮窗提示"
        case .dismissed:
            return isRunning
                ? "PiP 浮窗已收起：偵測進行中，切背景將暫停且無浮窗提示"
                : "PiP 浮窗已收起：偵測已停止，沒有在保護你；回 App 後須手動重新啟動鏡頭"
        case .idle:
            if isRunning {
                return multitaskingUnsupported
                    ? "PiP 背景偵測：已開啟但浮窗尚未武裝，且多工相機不支援或啟用失敗，切背景偵測將暫停且可能無浮窗"
                    : "PiP 背景偵測：已開啟但浮窗尚未武裝，切背景偵測將暫停且可能無浮窗（武裝成功後切背景才繼續偵測，耗電較高）"
            }
            return multitaskingUnsupported
                ? "PiP 暫停提示：已開啟，多工相機不支援或啟用失敗；下次啟動偵測後切背景偵測將暫停，浮窗只顯示暫停卡片"
                : "PiP 背景偵測：已開啟，下次啟動偵測後武裝視訊預覽浮窗；支援多工相機時切背景繼續偵測（耗電較高），不支援時切背景暫停"
        }
    }
    /// PiP source view（ContentView anchor chip 掛載點）。
    /// 預設關時只回 placeholder、不建 PiPController（lazy）；
    /// 開啟後回 controller 的 anchorView，UI 因 pipEnabled
    /// Published 變化重繪時即換上真 anchor，再經
    /// pipAnchorHosted 重驗/重建武裝。
    var pipAnchorView: UIView {
        pipEnabled ? pipController().anchorView
            : pipPlaceholderAnchorView
    }
    private let pipPlaceholderAnchorView = UIView()

    // MARK: - 熱更新參數消費（整組取代，見 HotUpdate.swift 檔頭）
    /// 已驗證熱更新包的參數快照。預設值單一來源 =
    /// HotUpdater.defaultParameters（parameterDefaults 表經
    /// 同一驗證入口組裝，含幀數與 road 參數）；本 struct
    /// 不重寫任何字面預設/fallback，改預設只改該表（與
    /// hotupdate.py 同步由 CI 把關）。包內缺席參數回預設，
    /// 絕不沿用上一包。processFrame 經 snap.hot 讀取。
    /// 消費落差（誠實註明，呼叫端文案同步揭露）：
    /// - vehicleNightThreshold 無日夜訊號：車輛（bicycle
    ///   固定例外，見 Detection.bicycleEnterThreshold）進場
    ///   門檻全天生效，不是只在夜間。
    /// - personThreshold 套 person 與 static；unknown 超
    ///   類別 Detector 不發出、深度未知障礙層不讀此值，
    ///   不假裝全覆蓋。
    /// - Detector 標籤挑選與進場判定同讀本快照門檻
    ///   （detectBatch 傳入），調參不被內建門檻繞過。
    /// - 續命門檻固定、立即進場/寬扁放行固定「進場門檻
    ///   +0.15」：調高進場門檻會連帶抬高立即進場線（效果被
    ///   放大），調低不改變續命線。
    struct HotParameters: Equatable {
        var vehicleNightThreshold: Double
        var personThreshold: Double
        var dangerTtcSeconds: Double
        var cautionTtcSeconds: Double
        /// 追蹤三層幀數（熱更新可調）：
        /// 消失預測撐框幀／連續觸發幀／消失取消幀。
        var predictMissFrames: Int
        var warningTriggerFrames: Int
        var warningCancelFrames: Int
        /// 前方車路 display-only 參數：與
        /// RoadAhead.HotParameters 同值，套用時轉交
        /// roadAheadService；不進警告決策。
        var roadQueryRadiusM: Double
        var roadEnterM: Double
        var roadExitM: Double
        var roadHoldS: Double
        var roadQueryMinIntervalS: Double
        /// 深度模型目標 fps（熱更新可調，預設 20）。
        var depthTargetFps: Double
        /// 偵測目標 fps（熱更新可調，預設 15）。
        var detectionTargetFps: Double

        init(_ params: HotUpdateParameters) {
            vehicleNightThreshold = params.vehicleNightThreshold
            personThreshold = params.personThreshold
            dangerTtcSeconds = params.dangerTtcSeconds
            cautionTtcSeconds = params.cautionTtcSeconds
            predictMissFrames = Int(params.predictMissFrames)
            warningTriggerFrames =
                Int(params.warningTriggerFrames)
            warningCancelFrames = Int(params.warningCancelFrames)
            roadQueryRadiusM = params.roadQueryRadiusM
            roadEnterM = params.roadEnterM
            roadExitM = params.roadExitM
            roadHoldS = params.roadHoldS
            roadQueryMinIntervalS = params.roadQueryMinIntervalS
            depthTargetFps = params.depthTargetFps
            detectionTargetFps = params.detectionTargetFps
        }

        init() {
            self.init(HotUpdater.defaultParameters)
        }

        var roadHotParameters: RoadAhead.HotParameters {
            RoadAhead.HotParameters(
                queryRadiusM: roadQueryRadiusM,
                roadEnterM: roadEnterM,
                roadExitM: roadExitM,
                roadHoldS: roadHoldS,
                queryMinIntervalS: roadQueryMinIntervalS)
        }
    }
    @Published private(set) var hotParameters = HotParameters()
    /// 目前參數來源版號；nil = 殼預設（bundled／未啟用／已退回）。
    @Published private(set) var hotParameterVersion: String?
    /// 最近一次整組被拒的參數鍵（未知鍵／越界／TTC 倒置）；
    /// 非空代表整組已退殼預設、無一鍵半套（all-or-nothing，
    /// 與 HotUpdater.effectiveParameters 語意一致）。
    @Published private(set) var hotParameterIgnoredKeys: [String] = []

    /// 偵測中絕不切換參數的引擎端把關（呼叫端把關的縱深防禦）：
    /// isRunning 或非前景時回 nil 且不動任何參數/狀態，呼叫端
    /// 須記 pending、停止且回前景後再套。健康退回亦同——偵測中
    /// 不換參數，UI/參數維持同一舊版對，停止後才同步退回。
    /// 內部 applyHotUpdateParameters 的 ["<running>"]/
    /// ["<notForeground>"] 是同義哨兵（非參數被拒鍵）：呼叫端
    /// 若收到須同 nil 記 pending，不可當整組被拒退殼預設、
    /// 不可把版號宣稱為生效版（參數根本未動）。
    @discardableResult
    func applyHotUpdateParametersIfIdle(
        _ parameters: HotUpdateParameters) -> [String]? {
        // 背景/inactive 不套參數（voip 保活下熱更新排隊訊息
        // 不可在背景切換）；呼叫端記 pending，回前景且停止
        // 後由使用者流程再套，不自動執行。
        guard !isRunning,
              UIApplication.shared.applicationState == .active
        else { return nil }
        let version = parameters.sourceVersion == "bundled"
            ? nil : parameters.sourceVersion
        return applyHotUpdateParameters(
            parameters.dictionary, version: version)
    }

    /// 退回殼預設（discard/未啟用/舊包不套時）。偵測中回
    /// false 不動參數，呼叫端記待同步、停止後重試。
    @discardableResult
    func resetHotUpdateParametersIfIdle() -> Bool {
        guard !isRunning,
              UIApplication.shared.applicationState == .active
        else { return false }
        applyHotUpdateParameters([:], version: nil)
        return true
    }

    /// 套用已驗證 parameters（呼叫端須先經 HotUpdater
    /// activeParameters(bundledVersion:) 驗簽鏈+bundle 版號
    /// 比較；本函式不自行驗簽）。偵測中呼叫一律 no-op 回
    /// ["<running>"] 不切換（舊入口亦受把關，防呼叫端漏擋）。
    /// 整組取代且 all-or-nothing：驗證單一入口
    /// HotUpdater.rejectedParameterKeys（未知鍵/非有限/超
    /// bounds/幀數非整數/超 4 位小數/跨參數有效值違規
    /// 含 TTC gap+ratio 與 road 遲滯帶），任一被拒整組退
    /// 殼預設、版號清 nil，不逐鍵半套冒充簽包意圖；被拒
    /// 鍵排序回傳。引擎不再自寫較弱的第二份檢查。
    /// 同值同版重套為 no-op（不 invalidate、不 bump）。
    /// 真的切換時 bumpGeneration 使在途舊參數幀 publish 時
    /// 失效（舊 clear 不可蓋過切換），並完整清已發布狀態。
    @discardableResult
    func applyHotUpdateParameters(_ parameters: [String: Double],
                                  version: String?) -> [String] {
        guard !isRunning else { return ["<running>"] }
        guard UIApplication.shared.applicationState == .active
        else { return ["<notForeground>"] }
        let rejected = HotUpdater.rejectedParameterKeys(
            from: parameters)
        let next: HotParameters
        let effectiveVersion: String?
        if rejected.isEmpty,
           let effective = HotUpdater.effectiveParameters(
               from: parameters,
               sourceVersion: version ?? "bundled") {
            next = HotParameters(effective)
            effectiveVersion = version
        } else {
            // rejected 非空，或驗證與組裝不一致（殼 bug）：
            // 整組退殼預設，絕不半套。
            next = HotParameters()
            effectiveVersion = nil
        }
        guard next != hotParameters
                || effectiveVersion != hotParameterVersion
                || rejected != hotParameterIgnoredKeys else {
            return rejected   // 同值重套：不無謂 invalidate
        }
        hotParameters = next
        roadAheadService.applyHotParameters(
            next.roadHotParameters)
        refreshSettingsSnapshot()
        hotParameterVersion = effectiveVersion
        hotParameterIgnoredKeys = rejected
        if !rejected.isEmpty {
            Self.log.notice(
                "hot parameters rejected as a whole: \(rejected.joined(separator: ","), privacy: .public)")
        }
        invalidateForHotParameterChange()
        return rejected
    }

    /// 參數切換的完整失效：在途幀以 generation 丟棄；已發布
    /// obstacles/degradedReasons/方向/warn/nearest 全清，
    /// 舊參數算出的 clear/障礙/降級理由不可繼續顯示。未偵測
    /// 時亦清（殘留舊結果不可在下次啟動前冒充現況），但不
    /// 覆寫 stop 的 notReady 文案語意——只降級不清警告等級：
    /// caution/danger 保留等級、附重新確認理由（fail-closed）。
    private func invalidateForHotParameterChange() {
        bumpGeneration()
        clearDirectionLock()
        obstacles = []
        sideWalls = SideWallDetector.Pair()
        warnTargetId = nil
        nearestId = nil
        // 套用只在未偵測時發生：已發布結果全清、回到未開始
        // 語意，不留「重新確認中」假裝有確認進行中；下次啟動
        // 以新參數從第一幀重新判定。
        let reason = "熱更新參數已切換，尚未開始偵測"
        degradedReasons = [reason]
        directionBlockedReasons = [reason]
        if state.level == .clear || state.level == .degraded {
            state = WarningState(
                level: .degraded,
                bannerText: "⚠ \(reason)，無法確認前方是否安全",
                nearestArrow: "—", nearestTitle: "尚未開始",
                nearestDistance: "", nearestSub: reason,
                gateReady: false, modeLabel: "待機")
        } else if state.level >= .caution,
                  !state.nearestSub.contains(reason) {
            state.nearestSub = [state.nearestSub, reason]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        updatePiPWarningBanner()   // 狀態寫入同步浮窗橫幅
    }

    /// 舊入口保留相容：同受偵測中把關（偵測中 no-op）。
    func resetHotUpdateParameters() {
        _ = resetHotUpdateParametersIfIdle()
    }

    /// 進場門檻（單一來源 Detection.enterThreshold）：
    /// bicycle 固定例外，vehicle 讀 vehicleNightThreshold
    /// （全天生效，見上），person/static/unknown 讀
    /// personThreshold（static 一併覆寫才不漏靜物；unknown
    /// Detector 不發出、深度未知層另有判準）。Detector
    /// 標籤挑選以同一函式、同一快照值判定。
    nonisolated static func effectiveEnterThreshold(
        _ det: Detection, hot: HotParameters) -> Float {
        Detection.enterThreshold(
            fineLabel: det.fineLabel, superClass: det.superClass,
            vehicleThreshold: hot.vehicleNightThreshold,
            personThreshold: hot.personThreshold)
    }


    let camera = CameraSession()
    /// PiP 視訊預覽＋背景偵測浮窗（程式碼編入正式 build，運行時開關
    /// pipEnabled 預設關；關閉時不建 controller、不武裝、
    /// 不浮起，行為與無 PiP 時完全一致）。lazy：首次開啟/
    /// 武裝/取 anchorView 才經 pipController() 建立。
    private var pip: PiPController?
    private func pipController() -> PiPController {
        if let pip { return pip }
        let controller = PiPController()
        controller.onEvent = { [weak self] event in
            self?.handlePiPEvent(event)
        }
        pip = controller
        return controller
    }
    nonisolated private let detector = Detector()
    nonisolated private let depth = DepthEstimator()
    /// 成對載入互斥：detector/depth 各自的 loadLock 只保
    /// 單顆原子性，不保「兩顆同版」；並行 loadModels
    /// （start 主執行緒＋watchdog/heal 背景）交錯時可
    /// 出現偵測新版＋深度舊版混搭服役，故整對載入
    /// （含 quarantine 後重取退回）在此鎖內一次完成。
    nonisolated private let modelPairLoadLock = NSLock()
    /// 成對換版原子閘門：modelPairLoadLock 只串行化載入
    /// 者，不擋推論——載入中 detector 已換新版、depth
    /// 還在 compile 的窗口，processFrame 會拿新偵測框
    /// 融合舊深度圖（瞬時混搭服役）。loadModels 開始即
    /// 進入 swapping（世代+1、清舊深度圖、作廢在途深度
    /// 嘗試），processFrame 在 swapping 期間誠實暫停、
    /// 世代已變的在途幀在 detect 後與 publish 前中止；
    /// 換版完成（成功或全敗卸載）才解除。
    nonisolated private let modelSwapLock = NSLock()
    nonisolated(unsafe) private var modelSwapGeneration = 0
    nonisolated(unsafe) private var modelSwapping = false
    /// 開始換版並回傳本輪世代號：載入者在載入前（begin
    /// 當下）捕捉此號，applyModelLoadResult 以此核對，
    /// 不可在載入完成後才讀世代——完成後讀到的是「當下」
    /// 世代，另一輪換版已開始/結束時會誤認或誤殺。
    @discardableResult
    nonisolated private func beginModelSwap() -> Int {
        modelSwapLock.lock()
        modelSwapGeneration += 1
        modelSwapping = true
        let generation = modelSwapGeneration
        modelSwapLock.unlock()
        depthLock.lock()
        lastDepthSnapshot = nil
        depthAttemptID += 1
        depthInFlight = false
        depthLock.unlock()
        // 追蹤/未知狀態不跨版本殘留：舊模型 track 不得
        // 在新版首幀 coasting 或與新偵測混算平滑距離。
        // 排 inferenceQueue 與 processFrame 串行——融合
        // 中途被換版打斷的幀先寫完、清理隨後抹除。
        busyLock.lock()
        let queue = inferenceQueue
        busyLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.tracks = []
            self.unknownTracks = []
            self.unknownCoast = []
            self.unknownCached = []
            self.unknownScanSaturated = false
            self.unknownLaneUnevaluableLeft = false
            self.unknownLaneUnevaluableRight = false
            self.unknownSidePlaneBlockedLeft = false
            self.unknownSidePlaneBlockedRight = false
            self.unknownDropOffUnevaluable = false
            self.unknownScannedCaptureT = -1
            self.sideWallTracker.reset()
            self.sideWallSmoothed = SideWallDetector.Pair()
            self.pendingEntries = []
            self.unknownCoverageBands = []
            self.unknownMaxContinuousUnknownM = 0
            self.unknownMaxContinuousUnknownLane = nil
            self.unknownRejectedWideLaneBlock = false
            self.unknownSaturatedNear = false
            self.lastDetectionGeneration = nil
            self.lastDetectionScorePath = nil
            self.unknownConfirmation.reset(generation: 0)
        }
        // ready 旗標與已發布狀態窗口期誠實失效；仍在
        // swapping 才動，避免排隊的 Task 在載入完成
        // 回呼設 true 後誤清。偵測中同步轉 notReady，
        // 不留舊 clear 可見到下一幀/watchdog。
        Task { @MainActor in
            guard self.currentModelSwapState().swapping else { return }
            self.detectorReady = false
            self.depthReady = false
            if self.isRunning {
                self.applyNotReady("模型切換中，警告暫停")
            }
        }
        return generation
    }
    nonisolated private func endModelSwap() {
        depthLock.lock()
        lastDepthSnapshot = nil
        depthAttemptID += 1
        depthInFlight = false
        depthLock.unlock()
        modelSwapLock.lock()
        modelSwapping = false
        modelSwapLock.unlock()
    }
    nonisolated private func currentModelSwapState()
        -> (generation: Int, swapping: Bool) {
        modelSwapLock.lock(); defer { modelSwapLock.unlock() }
        return (modelSwapGeneration, modelSwapping)
    }
    /// 成對載入結果：swapGeneration 為載入前 beginModelSwap
    /// 捕捉的本輪世代（非完成後讀的當下世代），
    /// requestedBackend 為本輪實際嘗試的選擇後端——
    /// 完成核對 selected≠requested 時補重載，不被
    /// modelRetryInFlight 吞掉閒置切換。
    struct ModelLoadResult {
        var detector: Bool
        var depth: Bool
        var swapGeneration: Int
        var requestedBackend: DepthEstimator.Backend
        /// 本輪是否啟動安全載入（interfaceOnly/不退
        /// cpuOnly）：完成回呼據此維護待延後 smoke。
        var startupSafe: Bool = false
        /// 本輪載入了未確認下載元件但未 smoke/confirm
        /// （啟動安全路徑）：介面 ready 後須序列化
        /// 重載完整 smoke 才 confirm。
        var deferredSmokeConfirm: Bool = false
    }
    /// 背景載入派工序號（主執行緒）：apply 只認最新派工，
    /// 舊派工的遲到回呼不清除新派工的 inFlight 旗標。
    private var modelLoadDispatchID = 0
    /// 載入進行中排隊的補重載意圖（閒置切換/start 核對
    /// 時 inFlight）：完成後核對 selected≠actual 即補
    /// 重載，不因旗標被吞。偵測中一般切換不排隊（下次
    /// 啟動生效，start/stop 核對補上）。
    private var modelReloadQueued = false
    /// 啟動安全載入（v1.42）：prepare 首次載入只做
    /// interfaceOnly、不退 cpuOnly 重試、未確認下載
    /// 元件不 smoke 也不 confirm；待介面 ready（或
    /// 使用者停止偵測）後序列化重載跑完整 smoke
    /// 確認。此旗標 = 有未確認元件待延後 smoke。
    private var startupSmokeConfirmPending = false
    /// 介面 ready（bridge ready 正向證明）或使用者
    /// 已啟動/停止偵測：延後模型工作（staging smoke/
    /// 未確認 smoke 確認）才允許，冷啟動期不並行。
    private var interfaceReadyForModelWork = false
    /// 首幀後啟用（activateAfterFirstFrame）once：
    /// CLLocationManager/RoadAhead rate-limit/
    /// WebDiagnostics 快照還原/授權 guidance 推導
    /// 全部延後到首幀後，init/首幀前主執行緒零重活。
    private var postFirstFrameActivated = false
    /// 派工背景成對載入（呼叫端已確認不在飛）：ready
    /// 先誠實清 false，換版窗口不宣稱舊模型就緒。
    /// F1：首次載入（prepare）亦走此路——全量 hash/
    /// compile/smoke/cpuOnly 重試全在 utility 背景，
    /// 主執行緒只派工與回呼更新狀態，不堵首幀。
    private func dispatchModelLoad(
        needDetector: Bool = true, needDepth: Bool = true,
        origin: String = "background",
        startupSafe: Bool = false) {
        modelRetryInFlight = true
        modelLoadDispatchID += 1
        let dispatchID = modelLoadDispatchID
        detectorReady = false
        depthReady = false
        let dispatchedAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let loaded = self.loadModels(
                needDetector: needDetector, needDepth: needDepth,
                startupSafe: startupSafe)
            let backgroundMs = Int(
                (ProcessInfo.processInfo.systemUptime
                    - dispatchedAt) * 1000)
            Task { @MainActor in
                self.applyModelLoadResult(
                    loaded, dispatchID: dispatchID)
                let readyMs = self.prepareUptime > 0
                    ? Int((ProcessInfo.processInfo.systemUptime
                        - self.prepareUptime) * 1000) : -1
                let line = "model load timing origin=\(origin)"
                    + " backgroundMs=\(backgroundMs)"
                    + " readyAfterPrepareMs=\(readyMs)"
                    + " detectorReady=\(self.detectorReady)"
                    + " depthReady=\(self.depthReady)"
                    + " mainThreadBlocked=false"
                Self.log.info("\(line, privacy: .public)")
                WebDiagnostics.shared.log(line)
            }
        }
    }
    /// 背景成對載入完成回呼：ready 雙側同步寫入（並以
    /// 實際 isReady 遮罩，loaded 宣稱與實體不符時誠實
    /// false），但世代已變/新一輪 swapping 中時不寫回
    /// 本輪結果，避免舊回呼在換版窗口宣稱就緒。完成後
    /// 核對排隊意圖與 selected≠actual：有排隊（閒置
    /// 切換/start 核對）且實際後端仍不符選擇，立即補
    /// 重載（即使已開始偵測，換版窗口誠實暫停）；無
    /// 排隊但閒置且選擇已在載入期間變更，同樣補重載。
    /// 載入失敗且選擇未變不自動重試成迴圈，等
    /// watchdog/start 核對。
    private func applyModelLoadResult(
        _ loaded: ModelLoadResult, dispatchID: Int) {
        guard dispatchID == modelLoadDispatchID else {
            return   // 新派工擁有旗標與排隊評估權
        }
        modelRetryInFlight = false
        // 待延後 smoke 維護：啟動安全輪載入未確認元件
        // 記 pending；非啟動安全輪（完整 smoke/隔離
        // 退回/bundled）完成即清 pending，不殘留重跑。
        if loaded.deferredSmokeConfirm {
            startupSmokeConfirmPending = true
        } else if !loaded.startupSafe {
            startupSmokeConfirmPending = false
        }
        let swapNow = currentModelSwapState()
        if swapNow.swapping {
            // 另一輪換版進行中：排隊意圖保留，待其完成
            // 回呼評估；選擇已變亦排隊，不被吞。
            if depthBackend != loaded.requestedBackend {
                modelReloadQueued = true
            }
            return
        }
        if swapNow.generation == loaded.swapGeneration {
            detectorReady = loaded.detector && detector.isReady
            detectorLoadFailure = detectorReady
                ? nil : detector.lastLoadFailureReason
            depthReady = loaded.depth && depth.isReady
        } else {
            // 世代已變（他輪載入插隊完成）：ready 以實體
            // 為準同步，不寫回本輪宣稱。
            detectorReady = detector.isReady
            detectorLoadFailure = detectorReady
                ? nil : detector.lastLoadFailureReason
            depthReady = depth.isReady
        }
        let queued = modelReloadQueued
        modelReloadQueued = false
        let backendMismatch = depth.loadedBackend != depthBackend
        if queued, backendMismatch {
            dispatchModelLoad()
        } else if !isRunning,
                  depthBackend != loaded.requestedBackend {
            reloadModelsFromStoreIfIdle()
        } else if startupSmokeConfirmPending,
                  interfaceReadyForModelWork, !isRunning {
            // 介面已 ready 且閒置：序列化重載跑完整
            // smoke 確認未確認元件（compile 閘門與
            // staging smoke 互斥，不並行）。
            dispatchModelLoad(origin: "deferredSmoke")
        }
        // 閒置橫幅同步（F1 背景載入完成回呼）：載入中
        // 文案不可在成功/失敗後殘留；偵測中由 publish/
        // watchdog 降級路徑接管，不在此覆寫。
        if !isRunning {
            if detectorReady {
                if state.bannerText.contains("模型載入中")
                    || state.bannerText.contains("模型未載入") {
                    state = WarningState()
                }
            } else {
                state.bannerText = modelRetryInFlight
                    ? "⚠ 辨識模型載入中，無法確認前方是否安全"
                    : "⚠ 辨識模型未載入，無法確認前方是否安全"
                state.nearestSub = modelRetryInFlight
                    ? "模型背景載入中，不會假裝能偵測"
                    : "模型載入失敗"
                        + (detectorLoadFailure.map {
                            "（\($0)）" } ?? "")
                        + "，不會假裝能偵測"
            }
            updatePiPWarningBanner()
        }
        noteModelServingState()
    }

    /// 深度後端載入結果 log（成功也要記）：selected（使用者
    /// 選擇）/actual（實際載入後端，未載入誠實記 none，
    /// 不拿 unload 後的預設值冒充）+ 版本與內容 identity。
    /// OSLog 同步記，另派 MainActor 進 WebDiagnostics 診斷
    /// log（真機複製回報看得到是哪個後端在跑）。回傳原
    /// 結果 tuple，讓 loadModels 每個 return 都經此處、
    /// 不漏記任一條成功/失敗路徑。
    nonisolated private func logDepthBackendOutcome(
        selected: DepthEstimator.Backend,
        result: ModelLoadResult) -> ModelLoadResult {
        let actual = depth.loadedBackend?.displayName ?? "none"
        let line = "depth backend selected="
            + "\(selected.displayName)(\(selected.rawValue))"
            + " actual=\(actual)"
            + " version=\(depth.plainModelVersion)"
            + " identity=\(depth.modelVersion)"
            + " detectorReady=\(result.detector)"
            + " depthReady=\(result.depth)"
        Self.log.info("\(line, privacy: .public)")
        Task { @MainActor in
            WebDiagnostics.shared.log(line)
        }
        return result
    }

    /// 模型載入單一入口（下載式，ModelStore 接線契約）：
    /// YOLO depth 模式 downloaded 雙模型成對載入——即使
    /// 呼叫端只缺一顆（watchdog/heal 的 needDetector/
    /// needDepth partial 重試）也兩顆一起載，禁止混搭；
    /// 相對深度模式只載 downloaded detector＋bundled
    /// 相對深度。pending 以 component mask 追蹤：只
    /// 消耗/confirm 本次真正載入元件（相對模式只
    /// confirm detector，depth 保持 untested 無限期
    /// pending；bundled 相對深度失敗不撤銷已證明
    /// detector，但整體誠實 not-ready）。任一顆載入
    /// 失敗即 quarantineFailedVersion 隔離該版，再重新
    /// verifiedInstalledModels 取 previous 成對載入，
    /// 取不到下載版才退 bundled。shared lease 涵蓋
    /// verified→load→confirm/quarantine 後 release。
    /// 不混搭（硬規則）：任一版成對載入任一顆失敗，
    /// 先 unload 雙顆（成功的那顆、以及 load() 失敗
    /// 時保留的舊模型一併卸下，isReady 雙 false），
    /// 才退下一版成對重載；退回版（previous/bundled）
    /// 任一顆再失敗同樣 unload 雙顆，bundled 亦失敗
    /// 回 (false, false) 誠實未就緒，絕不留一顆新版
    /// 配一顆舊版/bundled 服役。
    /// 全量雜湊+compile+smoke 可能數秒，呼叫端一律須
    /// 在背景執行緒（F1：prepare 首次載入亦走
    /// dispatchModelLoad 背景派工，主執行緒不同步呼叫
    /// 本函式）。已在此殼確認的下載元件與 bundled 只
    /// 做介面驗證免 smoke；pending/殼試用必 smoke。
    nonisolated func loadModels(needDetector: Bool = true,
                                needDepth: Bool = true,
                                startupSafe: Bool = false)
        -> ModelLoadResult {
        // 全域 compile/smoke 序列化：與 ModelStore
        // staging smoke 共用閘門，任一時刻只有一條
        // 路徑 compile/smoke（v1.42 單一路徑）。
        ModelStore.withModelCompileGate {
            loadModelsLocked(
                needDetector: needDetector,
                needDepth: needDepth,
                startupSafe: startupSafe)
        }
    }

    nonisolated private func loadModelsLocked(
        needDetector: Bool, needDepth: Bool,
        startupSafe: Bool) -> ModelLoadResult {
        let chosenBackend = DepthEstimator.Backend(
            rawValue: UserDefaults.standard
                .object(forKey: "depthBackend") as? String ?? "")
            ?? .yolo26Depth
        guard needDetector || needDepth else {
            return logDepthBackendOutcome(
                selected: chosenBackend,
                result: ModelLoadResult(
                    detector: detector.isReady,
                    depth: depth.isReady,
                    swapGeneration:
                        currentModelSwapState().generation,
                    requestedBackend: chosenBackend))
        }
        modelPairLoadLock.lock()
        defer { modelPairLoadLock.unlock() }
        // 世代號載入前捕捉（begin 當下），隨結果回傳
        // apply 核對；不可完成後才讀當下世代。
        let swapGeneration = beginModelSwap()
        defer { endModelSwap() }
        // 啟動安全輪載入未確認元件（interfaceOnly 未
        // smoke/confirm）時置 true，隨結果回報延後
        // smoke 確認待辦。
        var deferredSmokeConfirm = false
        func outcome(_ detectorOK: Bool, _ depthOK: Bool)
            -> ModelLoadResult {
            logDepthBackendOutcome(
                selected: chosenBackend,
                result: ModelLoadResult(
                    detector: detectorOK, depth: depthOK,
                    swapGeneration: swapGeneration,
                    requestedBackend: chosenBackend,
                    startupSafe: startupSafe,
                    deferredSmokeConfirm:
                        deferredSmokeConfirm))
        }
        // bundled-only 深度模式（相對 DepthAnythingV2/
        // DA3-Small、metric-inverse DepthPro2-B）：偵測
        // 模型照舊（下載版優先）+ bundled 深度成對載入
        // （下載版深度是 YOLO metric 深度，不混搭）；
        // 任一失敗卸雙顆誠實未就緒，不自動切回 YOLO 深度
        // 冒充使用者選擇（失敗不冒充）。新後端若漏進
        // 下方下載分支會被靜默載成 YOLO，禁止二分猜測。
        if chosenBackend.isRelativeAnchored
            || chosenBackend.isMetricInverseDepth {
            // 偵測模型仍用下載版（若有），只換深度後端；
            // 只消耗 detector 元件 attempt，depth 保持
            // untested 可無限期 pending、不 quarantine。
            var detectorOK = false
            if let downloaded = ModelStore
                .verifiedInstalledModels(components: [.detector]) {
                detectorOK = detector.load(
                    modelURL: downloaded.detectorURL,
                    version: "downloaded-\(downloaded.version)",
                    allowCPUOnlyFallback: !startupSafe,
                    interfaceOnly: downloaded.isConfirmed(.detector)
                        || startupSafe)
                if detectorOK {
                    // detector 已證明即 confirm 該元件：
                    // 之後 bundled 相對深度失敗不撤銷此
                    // 確認（整體仍誠實 not-ready），depth
                    // 元件不 confirm、不消耗 attempt。
                    // 啟動安全輪未確認元件只 interfaceOnly
                    // 未 smoke，不 confirm，記延後待辦。
                    if startupSafe,
                       !downloaded.isConfirmed(.detector) {
                        deferredSmokeConfirm = true
                    } else {
                        ModelStore.confirmVersionHealthy(
                            downloaded.version,
                            components: [.detector])
                    }
                } else {
                    detector.unload()
                    ModelStore.quarantineFailedVersion(
                        downloaded.version)
                }
                downloaded.lease?.release()
            }
            if !detectorOK {
                detectorOK = detector.loadBundled(
                    interfaceOnly: true,
                    allowCPUOnlyFallback: !startupSafe)
            }
            let depthOK = depth.loadBundled(
                backend: chosenBackend, interfaceOnly: true,
                allowCPUOnlyFallback: !startupSafe)
            guard detectorOK, depthOK else {
                detector.unload()
                depth.unload()
                Self.log.error(
                    "relative depth paired load failed (selected=\(chosenBackend.displayName, privacy: .public) detector=\(detectorOK, privacy: .public) depth=\(depthOK, privacy: .public)); unloaded both, honest not-ready")
                return outcome(false, false)
            }
            return outcome(true, true)
        }
        // 最多試 active＋previous 兩版下載版（外加防
        // verified 回傳同版的保險上限）：每版成對試載，
        // 任一失敗隔離後重取下一版，不混搭、不留壞版。
        var attemptedVersions = Set<String>()
        for _ in 0..<4 {
            guard let downloaded = ModelStore
                    .verifiedInstalledModels(
                        components: [.detector, .depth])
            else { break }
            guard !attemptedVersions.contains(downloaded.version)
            else {
                downloaded.lease?.release()
                break
            }
            attemptedVersions.insert(downloaded.version)
            let version = "downloaded-\(downloaded.version)"
            // 兩顆都試（不因第一顆失敗跳過第二顆的
            // 判定資訊，也不因第一顆成功就宣稱成對）。
            // depth 首次嘗試已由 verified 記 attempted：
            // 成功雙 confirm，失敗/crash 下一程序隔離。
            let detectorOK = detector.load(
                modelURL: downloaded.detectorURL, version: version,
                allowCPUOnlyFallback: !startupSafe,
                interfaceOnly: downloaded.isConfirmed(.detector)
                    || startupSafe)
            let depthOK = depth.load(
                modelURL: downloaded.depthURL, version: version,
                allowCPUOnlyFallback: !startupSafe,
                interfaceOnly: downloaded.isConfirmed(.depth)
                    || startupSafe)
            if detectorOK, depthOK {
                // 啟動安全輪：已確認元件照常 confirm，
                // 未確認元件未 smoke 不 confirm，記
                // 延後待辦（attempted 已落盤，crash
                // 下次啟動 quarantine 不 crash-loop）。
                var confirmComponents: Set<ModelComponent> = []
                for component in [ModelComponent.detector,
                                  .depth] {
                    if !startupSafe
                        || downloaded.isConfirmed(component) {
                        confirmComponents.insert(component)
                    } else {
                        deferredSmokeConfirm = true
                    }
                }
                if !confirmComponents.isEmpty {
                    ModelStore.confirmVersionHealthy(
                        downloaded.version,
                        components: confirmComponents)
                }
                downloaded.lease?.release()
                return outcome(true, true)
            }
            // 任一失敗整對不用：先 unload 雙顆——成功
            // 的那顆已換上本版、失敗的那顆還留著舊版，
            // 不卸就已是混搭，且退回版若再有一顆失敗
            // 會把混搭留下來服役。卸完才隔離本版、
            // 重取 previous 成對重載。
            detector.unload()
            depth.unload()
            Self.log.error(
                "downloaded models \(downloaded.version, privacy: .public) paired load failed (detector=\(detectorOK, privacy: .public) depth=\(depthOK, privacy: .public)); unloaded both, quarantining and falling back as a pair")
            // lease 持有中 quarantine：立即標 failed/改
            // 指標，實體刪除延後 lease 釋放執行。
            ModelStore.quarantineFailedVersion(downloaded.version)
            downloaded.lease?.release()
        }
        // 無可用下載版（或皆已隔離）：bundled 雙模型
        // 成對載入，兩顆都試、不短路。任一顆失敗
        // unload 雙顆回 (false, false)：成功的那顆
        // bundled 不得單獨服役、更不得與先前殘留
        // 的下載版混搭，誠實未就緒等 watchdog 重試。
        let detectorOK = detector.loadBundled(
            interfaceOnly: true,
            allowCPUOnlyFallback: !startupSafe)
        let depthOK = depth.loadBundled(
            interfaceOnly: true,
            allowCPUOnlyFallback: !startupSafe)
        guard detectorOK, depthOK else {
            detector.unload()
            depth.unload()
            Self.log.error(
                "bundled models paired load failed (detector=\(detectorOK, privacy: .public) depth=\(depthOK, privacy: .public)); unloaded both, models not ready")
            return outcome(false, false)
        }
        return outcome(true, true)
    }

    /// 目前偵測模型版本（downloaded-<版號> / bundled-… /
    /// none），供 UI 呈現模型來源。
    var detectorModelVersion: String { detector.modelVersion }
    var depthModelVersion: String { depth.modelVersion }
    /// 實際載入的深度後端（與使用者選擇 depthBackend
    /// 可能不同：偵測中切換待停止後重載）。未載入時
    /// 回 nil 誠實標示，不拿 unload 後的預設後端冒充。
    var actualDepthBackendIfLoaded: DepthEstimator.Backend? {
        depth.loadedBackend
    }
    /// 相容既有 UI 的非 optional 讀法：僅在 depthReady
    /// （且實體 isReady）時有意義，UI 已以 depthReady
    /// 遮罩；未載入時回選擇後端僅供文案佔位，呈現層
    /// 不可據此宣稱已載入。誠實值走
    /// actualDepthBackendIfLoaded。
    var actualDepthBackend: DepthEstimator.Backend {
        depth.loadedBackend ?? depthBackend
    }

    /// 閒置 reload（深度後端切換/停止後/下載完成）：
    /// 背景成對載入，任一失敗卸雙顆、隔離該版後成對
    /// 退 previous/bundled，不混搭。載入進行中呼叫不
    /// 被吞：排隊意圖記下，完成後核對 selected≠actual
    /// 補重載（applyModelLoadResult）。偵測中呼叫亦
    /// 排隊，停止核對時補上。
    func reloadModelsFromStoreIfIdle() {
        guard !isRunning, !modelRetryInFlight else {
            modelReloadQueued = true
            return
        }
        modelReloadQueued = false
        dispatchModelLoad()
    }
    private let haptics = Haptics()
    /// 警告聲音通道（.playback session＋方向 pan＋退避節奏），
    /// 取代舊系統音效與合成雙聲（兩者會被靜音開關吃掉且無降級提示）。
    private let sound = WarningSound()
    private let motion = CMMotionManager()

    private var cameraInterrupted = false
    private var mutedUntil: Date = .distantPast
    /// 最後一次 danger 幀時刻：danger 停留階梯降級的起算點。
    /// 舊版以「進入 danger 的時刻」起算，danger 持續越久、解除時
    /// 反而越能直跳綠色；改以最後 danger 幀起算才擋得住。
    private var lastDangerAt: Date = .distantPast
    /// 方向鎖：承諾方向後固定鎖 1.5 秒、不續期（見 resolveAvoidDirection）。
    private static let directionLockDuration: TimeInterval = 1.5
    /// 換向遲滯：新側向須連續出現這麼多幀才可承諾。
    private static let directionChangeConfirmFrames = 3
    private var lockedDirection: String?
    private var directionLockUntil: Date = .distantPast
    private var pendingDirection: String?
    private var pendingDirectionCount = 0
    private var pendingDirectionAt: Date = .distantPast
    /// 反向過渡（P0）：blocked/stop 打斷側向承諾時保留原側與
    /// stop 起始時刻，不可一幀清鎖讓次幀立即反向——使用者
    /// 正往原側執行中。反向須 stop 停留達此秒數且新側連續
    /// 確認滿幀數（urgent 2、一般 3）才可承諾。
    private static let directionReversalStopDwell: TimeInterval = 0.3
    private var directionBeforeStop: String?
    private var directionStopSince: Date?
    private var prepared = false
    /// motion handler 世代 + 最後樣本時刻（單調 uptime）+
    /// yaw/轉速：handler 在專屬 OperationQueue 執行（不佔
    /// 主執行緒——主執行緒被 WebUI/bridge 堵住時陀螺儀
    /// 樣本與幀 PTS 脫同步、watchdog 誤判無資料），全部
    /// 以 motionLock 保護。stop 前已排隊的舊樣本 handler
    /// 世代不符即丟棄，不寫入新 session。lastMotionAt 改
    /// uptime：牆鐘調整不可洗白/誤殺新鮮度。
    nonisolated(unsafe) private var motionSessionGeneration = 0
    nonisolated(unsafe) private var lastMotionAtUptime: TimeInterval = -.infinity
    nonisolated(unsafe) private var motionYawDeg: Double?
    nonisolated(unsafe) private var motionYawRateDegPerSec: Double = 0
    nonisolated(unsafe) private var lastYawSampleUptime: TimeInterval = -.infinity
    nonisolated(unsafe) private var lastYawSampleDeg: Double?
    nonisolated(unsafe) private var lastGyroPublishUptime: TimeInterval = -.infinity
    nonisolated(unsafe) private var lastGyroPublishTilt: Double = .nan
    /// 陀螺儀專屬佇列（serial）：handler 只寫樣本環/lock
    /// 狀態，Published 更新節流後派回主執行緒。
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "pedestrian.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    /// 最後 motion 樣本年齡秒（單調時鐘；無樣本 inf）。
    nonisolated func motionAgeSeconds() -> TimeInterval {
        motionLock.lock(); defer { motionLock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastMotionAtUptime
    }
    private func setMotionGraceUptime() {
        motionLock.lock()
        lastMotionAtUptime = ProcessInfo.processInfo.systemUptime
        motionLock.unlock()
    }
    /// 最後一次 publish 所依據幀的擷取時刻（單調時鐘）：
    /// watchdog 以擷取時刻 +1.2 秒降級，舊幀不再替自己續命。
    private var lastPublishCaptureUptime: TimeInterval = -.infinity
    private var watchdog: Timer?
    /// publish guard 丟棄計數（主執行緒）：guard 靜默丟棄
    /// 是偵測 1.2 秒未更新卻無痕的主因，計數＋節流 log
    /// 進診斷（5 秒至多一行），真機可定位是哪道 guard。
    private(set) var publishGuardDropCount = 0
    private var lastPublishGuardLogUptime: TimeInterval = -.infinity
    private func notePublishGuardDrop(_ reason: String) {
        publishGuardDropCount += 1
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPublishGuardLogUptime >= 5 else { return }
        lastPublishGuardLogUptime = now
        WebDiagnostics.shared.log(
            "publish guard drop count=\(publishGuardDropCount) reason=\(reason)")
        Self.log.error("publish guard drop count=\(self.publishGuardDropCount) reason=\(reason, privacy: .public)")
    }
    private var muteTimer: Timer?
    private var tiltInRange = true
    /// P0 #9 暫停/恢復非視覺訊號：true = 已發過暫停訊號、尚未發恢復
    /// 訊號。同狀態重複 applyNotReady/傾角幀/watchdog 不重發，
    /// 沉默才不會與安全混淆、也不轟炸。
    private var pausedSignalActive = false
    /// 恢復須 gateReady 連續穩定 0.8 秒才發（見 signalResumedIfStable）；
    /// 穩定期間再轉入暫停則取消待發恢復，暫停訊號不重發。
    private var resumePendingSince: Date?
    /// 暫停訊號未成功送達（靜音/雙通道關/播放失敗）：不 latch，
    /// 後續幀重試；恢復時仍要補發恢復訊號（P0-11）。
    private var pausedUndelivered = false
    /// 暫停/恢復訊號逐通道送達紀錄（第4輪C P0-2）：排程
    /// 成功先記送達，送達確認失敗（completion 錯誤/看門狗
    /// 逾時/中斷截斷）經通道回報撤銷該通道紀錄，只重播
    /// 失敗通道，不把已送達的另一通道一起重發。通道關閉/
    /// 靜音期間不算送達，開啟/取消靜音後補發該通道。
    private var pausedHapticDelivered = false
    private var pausedSoundDelivered = false
    private var resumeHapticDelivered = false
    private var resumeSoundDelivered = false
    /// 鏡頭硬體長邊 FOV（CameraSession verified 回報），
    /// 與設定不符時降級；unknown 時為 nil。
    private(set) var hardwareFovDeg: Double?
    /// FOV 驗證狀態是否 unknown（第5輪整合）：unknown 降級
    /// 擋方向，不可當相符；無回報時 geometry 用 .assumed。
    private(set) var fovStatusUnknown = true
    private(set) var fovUnknownReason: String? = "相機尚未組裝"
    /// 捲尺校準紀錄（markGeometryCalibrated 帶證據時建立，
    /// 持久化）；無紀錄時 geometry 不可宣稱校準。
    private(set) var geometryCalibrationRecord: GeometryCalibration?
    /// 切背景前暫停訊號 latch 快照（第5輪整合）：背景 stop
    /// 後送達失敗回報更新此快照，回前景 start 還原，
    /// publish 穩定後補發恢復，不 latch 假送達。
    private var backgroundPendingSignal:
        (active: Bool, undelivered: Bool,
         pausedHaptic: Bool, pausedSound: Bool,
         resumeHaptic: Bool, resumeSound: Bool)?
    /// 最近 heading 與其變化率（度/秒）：yaw 未量測/快速轉向
    /// 時降級且不給方向（第5輪P1）。nil = attitude 不可用。
    private(set) var yawDeg: Double?
    /// 障礙飽和（未知達上限/候選被 maxTracks 拒絕）由
    /// processFrame 隨 publish 傳入，不在此存。
    private var lastCameraRestartAt: Date = .distantPast
    /// 陀螺儀重啟節流獨立計（第4輪A P1-4）：舊版與相機共用
    /// lastCameraRestartAt，兩者互相吃掉對方的重試名額。
    private var lastMotionRestartAt: Date = .distantPast
    /// 模型背景重載進行中旗標（watchdog 用，主執行緒存取）。
    private var modelRetryInFlight = false
    /// 啟動耗時診斷（F1）：prepare 起點/首幀時刻
    /// （systemUptime）；handleFrame 非隔離讀寫，
    /// busyLock 保護首幀一次性標記。
    nonisolated(unsafe) private var prepareUptime: TimeInterval = 0
    nonisolated(unsafe) private var firstFrameUptime: TimeInterval = 0
    /// watchdog 重試節流（第2輪A P1-19）：模型/通道載入失敗
    /// 定期重試，不是一次失敗永久降級。
    private var lastModelRetryAt: Date = .distantPast
    private var lastPausedSignalAttemptAt: Date = .distantPast
    /// 恢復訊號未送達重試節流（latch 語意，見
    /// signalResumedIfStable）：送達才清 latch，未送達保留
    /// 待補發，重試間隔至少 2 秒不轟炸通道。
    private var lastResumeSignalAttemptAt: Date = .distantPast

    nonisolated private static let log = Logger(subsystem: "pedestrian.native", category: "WarningEngine")
    // 推論管線（背景 serial queue，忙碌時丟幀）。P0 #4：深度拆到
    // 獨立低優先 queue 非同步跑，偵測先行且發布不等深度；舊版深度
    // 排在偵測前同 queue，深度慢/失敗重試直接餓死偵測。
    // var：推論卡死自癒時整條 serial queue 換新（舊 queue 連同
    // 卡死任務一起放棄，見 healInferenceIfStalled）；busyLock
    // 保護讀寫，取用者先在鎖內快照再 dispatch。
    nonisolated(unsafe) private var inferenceQueue = DispatchQueue(label: "pedestrian.inference", qos: .userInitiated)
    // concurrent 僅為不讓卡死任務堵住 completion 記帳；同時
    // 實際在飛的深度 prediction 由 depthPhysicalInFlight 硬上限
    // 1 張把關（見 scheduleDepthIfDue），逾時只作廢結果、不疊加。
    nonisolated private let depthQueue = DispatchQueue(
        label: "pedestrian.depth", qos: .utility,
        attributes: .concurrent)
    nonisolated private let busyLock = NSLock()
    nonisolated(unsafe) private var inferenceBusy = false
    /// 推論卡死自癒（busyLock 保護）：busy 起始時刻（uptime）、
    /// 嘗試序號與管線 epoch。舊版 inferenceBusy 永真時所有新幀
    /// 被丟、watchdog 只降級＋重啟相機，推論永久沉默無自癒。
    /// 逾時門檻 3 秒：幀齡上限 0.7 秒、publish 降級 1.2 秒，
    /// 正常推論遠低於此；超過即視為卡死（ANE/模型/Vision 卡死），watchdog 誠實降級後重建管線。
    nonisolated private static let inferenceStallTimeout: TimeInterval = 3.0
    /// 已放棄但尚未返回的卡死任務上限：每個持一張相機 buffer
    /// （約 3.7MB）＋推論啟動記憶體。達上限不再放棄新任務
    /// 疊加，維持誠實降級等舊任務返回（或使用者重啟 session
    /// 亦受此上限，物理執行緒不可無界累積）。
    nonisolated private static let maxAbandonedInferenceTasks = 2
    nonisolated(unsafe) private var inferenceBusySince: TimeInterval = 0
    nonisolated(unsafe) private var inferenceAttemptID = 0
    nonisolated(unsafe) private var inferenceEpoch = 0
    nonisolated(unsafe) private var abandonedInferenceTasks = 0
    /// 連續自癒次數與下次自癒最早時刻（uptime）：退避
    /// 5→10→20→30 秒上限，避免重建風暴；任一現行嘗試正常
    /// 完成即歸零。
    nonisolated(unsafe) private var consecutiveInferenceHeals = 0
    nonisolated(unsafe) private var nextInferenceHealAt: TimeInterval = 0
    // generation：相機 queue 蓋章、主執行緒 bump，鎖保護跨執行緒存取。
    nonisolated private let generationLock = NSLock()
    nonisolated(unsafe) private var generationValue = 0
    nonisolated func currentGeneration() -> Int {
        generationLock.lock(); defer { generationLock.unlock() }
        return generationValue
    }
    @discardableResult
    nonisolated func bumpGeneration() -> Int {
        generationLock.lock(); defer { generationLock.unlock() }
        generationValue += 1
        return generationValue
    }
    /// 設定快照（lock 保護）：processFrame 在推論佇列讀取，
    /// 不可 DispatchQueue.main.sync 同步等主執行緒——主
    /// 執行緒被 WebUI/bridge/PiP 工作堵住時推論整條卡死、
    /// 偵測 1.2 秒未更新。主執行緒在設定/狀態變更點呼叫
    /// refreshSettingsSnapshot() 整組更新，推論只讀快照；
    /// 設定變更另有 bumpGeneration 使在途舊幀 publish 時
    /// 失效，快照短暫舊值不會發布舊幾何 clear。
    struct EngineSettingsSnapshot {
        var running = false
        var interrupted = false
        var height = 1.10
        var fov = 60.0
        var scale = 1.0
        var scaleCalibrated = false
        var scaleCalibratedModelVersion: String?
        var geometryCalibrated = false
        var tiltBias = 0.0
        var walk = 1.4
        var depthOn = true
        var hot = HotParameters()
        var fovKnowledge: FOVKnowledge = .assumed
        var calibration: GeometryCalibration?
        var hardwareFov: Double?
        /// App 在背景（主執行緒 refresh 時以
        /// applicationState 蓋章；進/回前景 handler 明示
        /// refresh）。推論/相機佇列不可直讀 UIKit 狀態，
        /// 背景 GPU 深度閘門與（整合後）偵測背景退路
        /// 皆讀此旗標。
        var appInBackground = false
    }
    nonisolated private let settingsLock = NSLock()
    nonisolated(unsafe) private var settingsSnapshotValue =
        EngineSettingsSnapshot()
    nonisolated func currentSettingsSnapshot() -> EngineSettingsSnapshot {
        settingsLock.lock(); defer { settingsLock.unlock() }
        return settingsSnapshotValue
    }
    /// 主執行緒整組刷新設定快照（設定 didSet 經
    /// saveSettings、hot 參數、FOV 回報、中斷回報、
    /// start/stop、init 結尾呼叫）。
    func refreshSettingsSnapshot() {
        let snap = EngineSettingsSnapshot(
            running: isRunning, interrupted: cameraInterrupted,
            height: phoneHeightM, fov: longEdgeFovDeg,
            scale: depthScale,
            scaleCalibrated: depthScaleCalibrated,
            scaleCalibratedModelVersion: depthScaleCalibratedModelVersion,
            geometryCalibrated: effectiveGeometryCalibrated,
            tiltBias: tiltBiasDeg, walk: effectiveWalkSpeed,
            depthOn: depthOn, hot: hotParameters,
            fovKnowledge: currentFovKnowledge,
            calibration: geometryCalibrationRecord,
            hardwareFov: hardwareFovDeg,
            // inactive（來電橫幅/控制中心/截圖 UI）同樣
            // 不可提交 GPU：非 .active 一律蓋背景章，
            // 不只 .background。
            appInBackground: UIApplication.shared
                .applicationState != .active)
        settingsLock.lock()
        settingsSnapshotValue = snap
        settingsLock.unlock()
    }
    // 深度狀態：inferenceQueue 讀、depthQueue 寫，depthLock 保護。
    // 新鮮度以 DepthMap.captureT/isFresh 判定；失敗不更新圖，
    // 改推 nextDepthAttemptAt 指數退避（P0 #4：舊版失敗每幀在
    // 偵測前重試，永久失敗時偵測被餓死）。
    nonisolated private let depthLock = NSLock()
    nonisolated(unsafe) private var lastDepthSnapshot: DepthMapSnapshot?
    nonisolated(unsafe) private var nextDepthAttemptAt: TimeInterval = 0
    nonisolated(unsafe) private var depthFailures = 0
    nonisolated(unsafe) private var depthInFlight = false
    /// 在途深度推論起始時刻與序號（第4輪A P1-12）：推論卡死
    /// 超過 10 秒視為失效、結果作廢；舊嘗試晚完成時以序號
    /// 擋下，不覆寫新圖。
    nonisolated(unsafe) private var depthInFlightSince: TimeInterval = 0
    nonisolated(unsafe) private var depthAttemptID = 0
    /// 實際執行中（尚未返回）的深度 prediction 數（depthLock
    /// 保護）：硬上限 1。舊版逾時只清邏輯旗標就放行新嘗試，
    /// concurrent queue 上每 10 秒疊一張卡死 prediction（各持
    /// 約 3.7MB buffer），無界累積。CoreML prediction 無法
    /// 取消，逾時只能作廢結果；新嘗試須等舊的物理返回後
    /// 才可派工，永不返回時深度維持誠實降級、偵測照常。
    nonisolated(unsafe) private var depthPhysicalInFlight = 0
    /// 深度實際 fps/耗時聚合（depthLock 保護，5 秒窗）：
    /// 真機驗 depthTargetFps 是否達成與 thermal 介入點。
    nonisolated(unsafe) private var depthCompletionCount = 0
    nonisolated(unsafe) private var depthDurationSum: TimeInterval = 0
    nonisolated(unsafe) private var depthStatsWindowStart: TimeInterval = 0
    /// 深度完成時刻環（depthLock，2 秒窗）：雷達左上
    /// 實時深度 fps 顯示，與偵測 fps 同跨度法。
    nonisolated(unsafe) private var depthCompletionTimes: [TimeInterval] = []
    /// 深度實時 fps（2 秒窗跨度法；最後完成 >2 秒前回 0，
    /// 不沿用舊值冒充實時）。
    nonisolated func depthFpsNow() -> Double {
        let now = Date().timeIntervalSince1970
        depthLock.lock(); defer { depthLock.unlock() }
        depthCompletionTimes.removeAll { now - $0 > 2 }
        guard depthCompletionTimes.count >= 2,
              let first = depthCompletionTimes.first,
              let last = depthCompletionTimes.last,
              last > first else { return 0 }
        let fps = Double(depthCompletionTimes.count - 1)
            / (last - first)
        return fps.isFinite && fps >= 0 ? fps : 0
    }
    // 以下只在 inferenceQueue 上存取
    nonisolated(unsafe) private var tracks: [ObstacleTrack] = []
    nonisolated(unsafe) private var nextTrackID = 1
    /// 未知障礙逐區塊確認軌跡（P0 #3 最多 3 塊，各自計 2 張確認；
    /// 舊版單一計數器只認最近一塊，其他塊永遠報不出來）。
    /// rate = 逐圖實測接近速率（圖齡補償的運動證據，P0-1）；
    /// levelRaw = 上次等級（遲滯，P1-12）；halfWidth/bearing 供
    /// coasting 沿用（P1-13）。
    nonisolated(unsafe) private var unknownTracks: [(lat: Double, dist: Double, count: Int, t: TimeInterval, rate: Double, levelRaw: Int, halfWidth: Double, bearing: Double, widthTruncated: Bool, blocksAhead: Bool, maxCautionOnly: Bool, yaw: Double?, measuredWidthM: Double?, latLoOff: Double?, latHiOff: Double?)] = []
    /// 未知障礙 coasting（第2輪A P1-13）：已確認未知物在新圖
    /// 掃不到/深度短暫過期時，短窗外推沿用，不一幀消失。
    nonisolated(unsafe) private var unknownCoast: [(lat: Double, dist: Double, t: TimeInterval, rate: Double, levelRaw: Int, halfWidth: Double, bearing: Double, until: TimeInterval, widthTruncated: Bool, yaw: Double?, blocksAhead: Bool, maxCautionOnly: Bool, measuredWidthM: Double?, latLoOff: Double?, latHiOff: Double?)] = []
    /// 已掃描過的深度圖 captureT：同一張圖只掃一次、只計一次確認，
    /// 結果快取到下一張圖（深度非同步後同圖會被多幀偵測重用，
    /// 不可每幀重掃把「2 張確認」灌成 1 張圖確認）。
    nonisolated(unsafe) private var unknownScannedCaptureT: TimeInterval = -1
    /// 最近一張判定 unevaluable 的圖：同圖後續幀不可因
    /// captureT 已登記就誤報已掃描可評估（第5輪P0-4）。
    nonisolated(unsafe) private var unknownUnevaluableCaptureT: TimeInterval = -1
    nonisolated(unsafe) private var unknownCached: [(dist: Double, lat: Double, bearing: Double, captureT: TimeInterval, halfWidth: Double, rate: Double, levelRaw: Int, widthTruncated: Bool, provisional: Bool, blocksAhead: Bool, maxCautionOnly: Bool, yaw: Double?, measuredWidthM: Double?, latLoOff: Double?, latHiOff: Double?)] = []
    /// 未知掃描飽和（truncated/達上限）隨快取保存至下一張
    /// 可評估新掃描：同圖後續幀不重掃，局部旗標只擋掃描幀
    /// 一幀、次幀假淨空（P0）。深度過期/unevaluable 不清，
    /// 只有新掃描可評估且未飽和才清。
    nonisolated(unsafe) private var unknownScanSaturated = false
    /// 分車道不可評估（整合接線）：左/右車道深度覆蓋不足
    /// 只擋該側閃避方向，不再以 truncated 全擋保守處理
    /// （另一側可評估且車道淨空時仍可給該側方向，降級
    /// 文案明示不足側）。與 unknownScanSaturated 同生命
    /// 週期：可評估新掃描才更新/清除，unevaluable 不清，
    /// 同圖後續幀沿用至下一張可評估掃描。
    nonisolated(unsafe) private var unknownLaneUnevaluableLeft = false
    nonisolated(unsafe) private var unknownLaneUnevaluableRight = false
    /// 縱向側平面 TierA/TierB 側擋（右牆維修 A）：
    /// TierA 不發障礙、TierB 發整形障礙並同設旗標，
    /// 皆只擋該側閃避車道（中央 TierB 防導向穿牆）。
    /// 與分車道旗標同生命週期（可評估新掃描才更新，unevaluable 不清），
    /// 但不進 degraded/不擋綠——publish 獨立參數傳入，
    /// 只在 avoidDirection 處 OR 進 laneBlocked。
    nonisolated(unsafe) private var unknownSidePlaneBlockedLeft = false
    nonisolated(unsafe) private var unknownSidePlaneBlockedRight = false
    /// 落差層不可評估（整合接線）：地面比值 k 估不出時
    /// dropOffEvaluable=false、落差候選整層缺席，舊版
    /// truncated 不含此因而完全沉默。存在即降級＋擋
    /// 方向（落差可能在任一側漏檢），同上生命週期。
    nonisolated(unsafe) private var unknownDropOffUnevaluable = false
    /// Q5/Q6 掃描記帳快取（同生命週期）：分帶覆蓋、
    /// 連續 unknown、被拒寬塊/近距飽和，隨 publish
    /// 進 CoverageAssessment/降級揭露。
    nonisolated(unsafe) private var unknownCoverageBands:
        [DepthEstimator.DepthCoverageBand] = []
    nonisolated(unsafe) private var unknownMaxContinuousUnknownM:
        Double = 0
    nonisolated(unsafe) private var unknownMaxContinuousUnknownLane:
        String? = nil
    nonisolated(unsafe) private var unknownRejectedWideLaneBlock =
        false
    nonisolated(unsafe) private var unknownSaturatedNear = false
    /// Q6 世代/score-path 切換偵測（inferenceQueue）：
    /// 切換即清 tracks/snapshot/pending/saturation，
    /// 舊確認不沿用；late results 另以 generation 把關。
    nonisolated(unsafe) private var lastDetectionGeneration: Int?
    nonisolated(unsafe) private var lastDetectionScorePath: String?
    nonisolated(unsafe) private var unknownConfirmation =
        DistinctCaptureConfirmation()
    nonisolated(unsafe) private var lastProcessFrameT:
        TimeInterval?
    /// 側牆平滑器與最近平滑結果（inferenceQueue 存取）：
    /// 每張新深度圖更新一次，同圖多幀不重複計入 5 幀窗。
    nonisolated(unsafe) private var sideWallTracker = SideWallTracker()
    nonisolated(unsafe) private var sideWallSmoothed
        = SideWallDetector.Pair()
    nonisolated(unsafe) private var frameTimes: [TimeInterval] = []
    /// 傾角樣本環（主執行緒寫、推論讀）：以幀 PTS 取最近樣本，
    /// 傾角與幀同步（P0-12），不用推論開始時的最新值冒充幀時刻。
    nonisolated private let motionLock = NSLock()
    nonisolated(unsafe) private var motionSamples: [IMUSample] = []
    /// 待確認新目標（進場時間累積，P0-13）：inferenceQueue 存取。
    nonisolated(unsafe) private var pendingEntries:
        [(superClass: SuperClass, bbox: CGRect, count: Int,
          t: TimeInterval, firstT: TimeInterval,
          firstArea: Double,
          confirmation: DistinctCaptureConfirmation)] = []
    /// 偵測閘門相位鎖定（busyLock 保護，v1.54）：下次
    /// 偵測到期時刻（uptime）。鏡像深度端
    /// nextDepthAttemptAt：接受時下次到期 = 本次到期
    /// + interval，而非接受時刻 + interval，否則 30fps
    /// 供幀格點把 20fps 目標量化成 15fps
    /// （0/66.7/133.3ms…）；相位鎖定後接受間隔交替
    /// 66.7/33.3ms，平均 50ms = 20fps。0 = 立即到期
    /// （啟動/自癒重置）。
    nonisolated(unsafe) private var nextDetectionDueUptime: TimeInterval = 0
    /// processFrame 分段計時聚合（inferenceQueue 存取，
    /// 5 秒窗）：總/detect/scan/側牆 avgMs 診斷 log 用，
    /// 只記帳不進警告決策。scan/側牆只在新深度圖掃描
    /// 幀執行，計數分開（scanN/sideWallN），avg 分母
    /// 用各自計數，不被未掃描幀稀釋。
    nonisolated(unsafe) private var frameTimingCount = 0
    nonisolated(unsafe) private var frameTimingTotalSum: TimeInterval = 0
    nonisolated(unsafe) private var frameTimingDetectSum: TimeInterval = 0
    nonisolated(unsafe) private var frameTimingScanCount = 0
    nonisolated(unsafe) private var frameTimingScanSum: TimeInterval = 0
    nonisolated(unsafe) private var frameTimingSideWallCount = 0
    nonisolated(unsafe) private var frameTimingSideWallSum: TimeInterval = 0
    nonisolated(unsafe) private var frameTimingWindowStart: TimeInterval = 0

    init() {
        let d = UserDefaults.standard
        // init 賦值不觸發 didSet，載入值在此驗證（P1-17）。
        phoneHeightM = Self.sanitizedSetting(
            d.object(forKey: "phoneHeightM") as? Double ?? 1.10,
            0.8...1.4, fallback: 1.10)
        longEdgeFovDeg = Self.sanitizedSetting(
            d.object(forKey: "longEdgeFovDeg") as? Double ?? 60,
            40...85, fallback: 60)
        depthScale = Self.sanitizedSetting(
            d.object(forKey: "depthScale") as? Double ?? 1.0,
            0.5...2.0, fallback: 1.0)
        walkSpeed = Self.sanitizedSetting(
            d.object(forKey: "walkSpeed") as? Double ?? 1.4,
            0.6...2.2, fallback: 1.4)
        // 校準旗標＋模型版本持久化載入：旗標為真但版本缺失/
        // 為 "none"（未載入模型時的哨兵）視為未校準，不讓
        // 損壞的 UserDefaults 冒充捲尺宣稱；未校準時不保留
        // 舊版本，避免日後旗標被誤開時舊宣稱復活。
        let savedCalibratedVersion =
            d.object(forKey: "depthScaleCalibratedModelVersion") as? String
        // 證據綁定：宣稱須同時有模型 identity 與合理證據
        // （fit≥3、holdout 誤差 ≤0.35m 且 ≤15%）才復活；
        // 無證據舊宣稱一律降為未校準（fail-closed）。
        let savedEvidence: (Double, Double, Int)? = {
            guard let err = d.object(
                    forKey: "depthCalHoldoutMaxErrorM") as? Double,
                  let dist = d.object(
                    forKey: "depthCalHoldoutDistanceM") as? Double,
                  let fit = d.object(
                    forKey: "depthCalFitPointCount") as? Int,
                  err.isFinite, err >= 0, err <= 0.35,
                  dist.isFinite, dist > 0, err / dist <= 0.15,
                  fit >= 3 else { return nil }
            return (err, dist, fit)
        }()
        if (d.object(forKey: "depthScaleCalibrated") as? Bool ?? false),
           let v = savedCalibratedVersion, !v.isEmpty, v != "none",
           let ev = savedEvidence {
            depthScaleCalibrated = true
            depthScaleCalibratedModelVersion = v
            depthScaleCalibrationEvidence = ev
        } else {
            depthScaleCalibrated = false
            depthScaleCalibratedModelVersion = nil
            depthScaleCalibrationEvidence = nil
        }
        tiltBiasDeg = Self.sanitizedSetting(
            d.object(forKey: "tiltBiasDeg") as? Double ?? 0,
            -10...10, fallback: 0)
        // 校準紀錄載入（第5輪整合）：旗標與有效紀錄成對才
        // 成立。欄位缺失、紀錄未通過 isVerified（holdout
        // 缺失/超限、bias/FOV/高度非有限或越界）、或紀錄
        // 高度與現行設定差 >2cm（Geometry
        // .isCalibrationVerified 同判準）時，旗標一律降
        // false 且不保留紀錄——舊版只載旗標、紀錄缺失時
        // geometryCalibrated 仍 true，UI/bridge/lat 不確定性
        // 會以已校準呈現（fail-closed 破口）。未宣稱時亦
        // 不造紀錄，避免舊紀錄日後被誤開旗標復活。
        let savedGeometryRecord: GeometryCalibration? = {
            guard d.object(forKey: "geometryCalibrated") as? Bool ?? false,
                  let recBias = d.object(
                      forKey: "geoCalTiltBiasDeg") as? Double,
                  let recFov = d.object(
                      forKey: "geoCalLongEdgeFovDeg") as? Double,
                  let recHeight = d.object(
                      forKey: "geoCalPhoneHeightM") as? Double,
                  let recHoldout = d.object(
                      forKey: "geoCalHoldoutRelErr") as? Double
            else { return nil }
            let rec = GeometryCalibration(
                tiltBiasDeg: recBias, longEdgeFovDeg: recFov,
                phoneHeightM: recHeight,
                holdoutMaxRelativeError: recHoldout,
                holdoutSampleCount: 1)
            guard rec.isVerified,
                  abs(phoneHeightM - rec.phoneHeightM) <= 0.02
            else { return nil }
            return rec
        }()
        geometryCalibrationRecord = savedGeometryRecord
        geometryCalibrated = savedGeometryRecord != nil
        previewOn = d.object(forKey: "previewOn") as? Bool ?? true
        perfOn = d.object(forKey: "perfOn") as? Bool ?? true
        soundOn = d.object(forKey: "soundOn") as? Bool ?? true
        vibrationOn = d.object(forKey: "vibrationOn") as? Bool ?? true
        depthOn = d.object(forKey: "depthOn") as? Bool ?? true
        // PiP 開關預設關：無紀錄/損壞值一律關，不自動浮窗。
        pipEnabled = d.object(forKey: "pipEnabled") as? Bool ?? false
        arWallEnabled = d.object(forKey: "arWallEnabled") as? Bool ?? false
        depthBackend = DepthEstimator.Backend(
            rawValue: d.object(forKey: "depthBackend") as? String ?? "")
            ?? .yolo26Depth
        autoSpeedEnabled = d.object(forKey: "autoSpeedEnabled")
            as? Bool ?? false
        roadAheadEnabled = d.object(forKey: "roadAheadEnabled")
            as? Bool ?? false
        roadAheadService.onState = { [weak self] s in
            guard let self else { return }
            let prev = self.roadAheadState
            self.roadAheadState = s
            // map 診斷 log（第29項）：固定格式結構化行
            // （RoadAhead.mapLogLine，含 rawNearest/
            // suppress/cacheAge/headingSrc/query 拆欄/
            // trigger miss），不記精確座標軌跡；閘門鍵
            // 變化才記不刷屏。export 摘要每筆更新最新行
            // （cacheAge 不凍結），不逐筆 log。
            let mapLine = RoadAhead.mapLogLine(s)
            WebDiagnostics.shared.setRoadSummary(mapLine)
            if RoadAhead.mapLogGateKey(s)
                != RoadAhead.mapLogGateKey(prev) {
                WebDiagnostics.shared.log(mapLine)
            }
            // 第28項：road 狀態不進 EngineSettingsSnapshot
            // （無 road 欄位、effectiveWalkSpeed 亦不受
            // 影響），不在此 refresh——display-only 更新
            // 不得觸發推論設定快照重建/額外 MainActor 工作。
            // 車路狀態變化當下同步 PiP（第25項前半）：
            // onRoad/side/waiting 原因/過期不等偵測下一
            // 幀 publish 才進浮窗；未武裝/未開 PiP 時
            // updatePiPWarningBanner 內部守衛直接返回。
            self.updatePiPWarningBanner()
        }
        // 授權協調接線：motion probe 注入、狀態變化
        // 重推導 guidance；共用中心授權廣播與 motion
        // 狀態變化都只刷新推導，不在此跳框。
        authorizationCoordinator.motionProbe = { [weak self] in
            self?.speedFusion.probeMotionAuthorization()
                ?? false
        }
        authorizationCoordinator.onChange = { [weak self] in
            self?.refreshAuthorizationGuidance()
        }
        SharedLocationAuthorization.shared
            .registerAuthorizationHandler { [weak self] _ in
                self?.refreshAuthorizationGuidance()
            }
        speedFusion.onMotionStateChange = { [weak self] in
            guard let self else { return }
            self.refreshAuthorizationGuidance()
            self.refreshAutoSpeedIdleStatusText()
        }
        // probe 完成/錯誤回報協調者：仍未決定即退回
        // pending＋probe 失敗，awaiting 即時解除、
        // 「授權步態」重試按鈕恢復（不卡 awaiting
        // 等逾時）；已授權/已拒絕清該項。SpeedFusion
        // 隨後另發 onMotionStateChange 刷新文案。
        speedFusion.onMotionProbeFinished = { [weak self] in
            guard let self else { return }
            self.authorizationCoordinator
                .noteMotionProbeFinished(
                    context: self.authorizationContext)
        }
        // 冷啟動 persisted-on：不自動跳授權框、不登記
        // pending；guidance 純推導（拒絕/精確關閉有
        // 設定按鈕、定位未決定有「授權定位」按鈕、
        // motion notDetermined 有「授權步態」按鈕，
        // 皆打破跨 session 迴圈）。
        // 冷啟動 guidance/coldLaunch 延後到首幀後
        // activateAfterFirstFrame：此處推導會建立
        // CLLocationManager 並觸發診斷快照還原，
        // 首幀前主執行緒零重活（v1.42）。
        speedFusion.onEstimate = { [weak self] estimate in
            guard let self else { return }
            self.measuredSpeedMps = estimate?.speedMps
            self.measuredSpeedSource = estimate?.source
            self.speedWarningMps = estimate?.warningSpeedMps
            self.speedEstimateUptime =
                estimate?.updatedUptime ?? -1e9
            // 輕量刷新快照 walk，不走 saveSettings
            // （不可 bump generation/清 tracking）。
            self.refreshSettingsSnapshot()
        }
        speedFusion.onStatus = { [weak self] text in
            guard let self, self.autoSpeedEnabled else { return }
            self.speedStatusText = text
        }
        // 冷啟動文案由 guidance 推導，不寫死。
        refreshAutoSpeedIdleStatusText()
        refreshSettingsSnapshot()
        // v1.54 冷啟動：已 active 先宣告前景，首載即建
        // GPU+ANE 雙槽；否則延後回前景補建（仍正確）。
        if UIApplication.shared.applicationState == .active {
            detector.setExecutionState(.foreground)
        }
        // Q6：deferred retry 設定（啟動掃 retained
        // staging；回前景/停止偵測再觸發）。
        configureModelDeferredRetry()
        noteModelServingState()
        // 生命週期 fail-closed 觀察者在 init 就裝（不依賴
        // ContentView 掛載/scenePhase）：inactive 暫停、
        // 背景暫停＋armed 洩漏清理＋no-start watchdog、
        // 回前景（willEnterForeground 與 inactive→active 的
        // didBecomeActive 兩路徑）收窗。queue=.main 保證主
        // 執行緒，assumeIsolated 安全；observer 隨 engine
        // 存活不重複註冊。各 handler 皆冪等，與 ContentView
        // scenePhase 重複呼叫無害。
        let center = NotificationCenter.default
        _ = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // v1.54 偵測雙槽：inactive 即切 ANE 背景槽，
                // GPU 槽只在真正 active 使用（背景 GPU 未驗）。
                self?.detector.setExecutionState(.backgroundSafe)
                self?.suspendForInactive()
            }
        }
        _ = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidEnterBackground() }
        }
        _ = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleReturnToForeground() }
        }
        _ = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleReturnToForeground() }
        }
        // 截圖：系統截圖 UI 會使 App inactive，延長寬限，
        // 不因截圖停偵測（真背景仍立即 suspend）。
        _ = center.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.extendInactiveGraceForScreenshot()
            }
        }
    }

    /// 設定/靜音變更使已發布狀態失效（第5輪P1）：舊 clear
    /// 是以舊設定算的，變更後下一幀前不可繼續顯示綠/方向。
    /// 只降級不清警告等級（caution/danger 保留，fail-closed），
    /// 方向鎖轉 stop 過渡（保留原側，反向須停留＋連續確認，
    /// 見 transitionDirectionLockToStop），待新幀重新承諾。
    func invalidatePublishedState(reason: String = "設定已變更，重新確認中") {
        guard isRunning else { return }
        transitionDirectionLockToStop()
        if state.level == .clear || state.level == .degraded {
            state = WarningState(
                level: .degraded,
                bannerText: "⚠ \(reason)，無法確認前方是否安全",
                nearestArrow: "—", nearestTitle: "尚未開始",
                nearestDistance: "", nearestSub: reason,
                gateReady: false, modeLabel: "待機")
        } else if state.level >= .caution,
                  !state.nearestSub.contains(reason) {
            state.nearestSub = [state.nearestSub, reason]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        updatePiPWarningBanner()   // 降級即同步浮窗，不停舊 clear
    }

    /// A8：changed=false（didSet 同值重寫，Swift 同值賦值
    /// 亦觸發 didSet）只持久化，不 bump、不清 track/深度
    /// 快照、不失效已發布狀態——滑桿拖動/bridge 同步反覆
    /// 送同值不可反覆清警告歷史。真變更（或校準入口明示
    /// 呼叫，預設 true）才走下方失效。數值欄以 sanitized
    /// 後的值比 oldValue（夾範圍/NaN 回預設後與舊值相同
    /// 亦屬同值），與校準撤銷判定一致。
    private func saveSettings(changed: Bool = true) {
        // didSet 路徑才進得來（init 賦值不觸發）：設定變更
        // 當下舊發布狀態失效，不等下一幀（第5輪P1）。
        // markGeometryCalibrated 內部寫入亦同，保守降級一幀。
        // P0 設定 generation：變更先 bump，在途舊幀（推論中/
        // 深度中）publish 與深度完成時 generation 不符直接
        // 丟棄，不可以新舊混合幾何發布或重新承諾方向；已存
        // 深度快照/track 亦是舊設定幾何，一併清掉，新設定幀
        // 在新深度到達前 depthFresh=false 擋方向、不給綠。
        if changed {
            // 先 refresh 後 bump（比照 hot 路徑）：bump 後
            // 蓋章的新 generation 幀必須讀到新快照；舊序
            // bump→(UserDefaults 寫入)→refresh 之間的新幀
            // 會以新 generation 配舊幾何快照發布一幀。
            // refresh 先行時，bump 前蓋章的舊幀 generation
            // 不符在 publish 被丟棄，不存在新舊混搭窗口。
            refreshSettingsSnapshot()
            bumpGeneration()
            clearTrackingState(resetTrackIDs: false)
            invalidatePublishedState()
        }
        let d = UserDefaults.standard
        d.set(phoneHeightM, forKey: "phoneHeightM")
        d.set(geometryCalibrated, forKey: "geometryCalibrated")
        d.set(longEdgeFovDeg, forKey: "longEdgeFovDeg")
        d.set(tiltBiasDeg, forKey: "tiltBiasDeg")
        d.set(depthScale, forKey: "depthScale")
        d.set(depthScaleCalibrated, forKey: "depthScaleCalibrated")
        if let v = depthScaleCalibratedModelVersion {
            d.set(v, forKey: "depthScaleCalibratedModelVersion")
        } else {
            d.removeObject(forKey: "depthScaleCalibratedModelVersion")
        }
        // 證據只與成立中的宣稱成對保存；宣稱撤銷（手動改
        // 倍率/清設定/無證據入口）時證據鍵一併清除，不留
        // 可被日後誤開旗標復活的半套紀錄。
        if depthScaleCalibrated, let ev = depthScaleCalibrationEvidence {
            d.set(ev.holdoutMaxErrorM,
                  forKey: "depthCalHoldoutMaxErrorM")
            d.set(ev.holdoutDistanceM,
                  forKey: "depthCalHoldoutDistanceM")
            d.set(ev.fitPointCount, forKey: "depthCalFitPointCount")
        } else {
            d.removeObject(forKey: "depthCalHoldoutMaxErrorM")
            d.removeObject(forKey: "depthCalHoldoutDistanceM")
            d.removeObject(forKey: "depthCalFitPointCount")
        }
        if let rec = geometryCalibrationRecord {
            d.set(rec.tiltBiasDeg, forKey: "geoCalTiltBiasDeg")
            d.set(rec.longEdgeFovDeg, forKey: "geoCalLongEdgeFovDeg")
            d.set(rec.phoneHeightM, forKey: "geoCalPhoneHeightM")
            d.set(rec.holdoutMaxRelativeError ?? -1,
                  forKey: "geoCalHoldoutRelErr")
        } else {
            d.removeObject(forKey: "geoCalTiltBiasDeg")
            d.removeObject(forKey: "geoCalLongEdgeFovDeg")
            d.removeObject(forKey: "geoCalPhoneHeightM")
            d.removeObject(forKey: "geoCalHoldoutRelErr")
        }
        d.set(walkSpeed, forKey: "walkSpeed")
        d.set(previewOn, forKey: "previewOn")
        d.set(perfOn, forKey: "perfOn")
        d.set(soundOn, forKey: "soundOn")
        d.set(vibrationOn, forKey: "vibrationOn")
        d.set(depthOn, forKey: "depthOn")
        d.set(pipEnabled, forKey: "pipEnabled")
        refreshSettingsSnapshot()
    }

    func clearSettings() {
        // 背景/inactive 一律拒（引擎層縱深防禦，handler 亦擋）：
        // voip 保活下排隊的 JS clearSettings 不可在背景整包
        // 重置校準/通道/PiP；回前景由使用者重新操作。
        guard UIApplication.shared.applicationState == .active
        else { return }
        // pipEnabled 先設：先解除武裝/收窗，再動其他設定，
        // 避免其他設定 didSet 期間浮窗仍武裝；同值（本來就
        // 關）didSet 不觸發，殘留 phase 在此強制清理。
        pipEnabled = false
        arWallEnabled = false
        autoSpeedEnabled = false
        roadAheadEnabled = false
        // 兩開關皆關：取消全部授權 pending（同值
        // didSet 未觸發時亦明示），guidance 隨推導清。
        authorizationCoordinator.cancelPending()
        depthBackend = .yolo26Depth
        forceClearPiPState()
        // 清設定含撤銷校準宣稱：depthScale 本來就是 1.0 時
        // didSet 同值不撤銷，須在此明示（第3輪整合）。
        depthScaleCalibrated = false
        depthScaleCalibratedModelVersion = nil
        geometryCalibrated = false
        geometryCalibrationRecord = nil
        phoneHeightM = 1.10; longEdgeFovDeg = 60; tiltBiasDeg = 0
        depthScale = 1.0
        walkSpeed = 1.4; previewOn = true; soundOn = true
        vibrationOn = true; depthOn = true; perfOn = true
        refreshSettingsSnapshot()
        // pipEnabled 已於函式開頭先設並清理殘留 phase。
    }

    /// 舊無參數入口保持不可宣稱（同 markGeometryCalibrated）：
    /// 無擬合/holdout 證據的呼叫不可把 depthScaleCalibrated
    /// 打開冒充捲尺驗證。校準流程須改用下方帶證據的入口
    /// （接線：校準 UI 完成擬合＋holdout 後，以擬合倍率、
    /// holdout 誤差/距離、擬合點數與校準當下
    /// depth.modelVersion（內容 identity）呼叫）。
    func markDepthScaleCalibrated() {
        depthScaleCalibrated = false
        depthScaleCalibratedModelVersion = nil
        depthScaleCalibrationEvidence = nil
        depth.setScale(depthScale, calibrated: false)
    }

    /// 深度尺度校準宣稱（帶證據驗證）：須同時給擬合倍率、
    /// holdout（未參與擬合的距離）最大誤差、擬合點數與
    /// 校準當下的模型 identity。證據不合理（倍率非有限/
    /// 超 0.5–2.0、holdout 誤差 >0.35m 或 >15%、點數 <3）
    /// 或 identity 與目前載入模型不符（換模型後拿舊證據
    /// 宣稱）、或目前為相對後端（V2/DA3-Small，錨定非
    /// 捲尺校準）一律不宣稱。成立時證據＋identity＋倍率成對
    /// 持久化；換模型後 effective/applyScaleSetting 皆
    /// 失效，且舊倍率不再套用到新模型（scheduleDepthIfDue
    /// 以 1.0 未校準排程），須對新模型重新校準。
    /// - Returns: 是否接受宣稱。
    @discardableResult
    func markDepthScaleCalibrated(fittedScale: Double,
                                  holdoutMaxErrorM: Double,
                                  holdoutDistanceM: Double,
                                  fitPointCount: Int,
                                  modelIdentity: String) -> Bool {
        let version = depth.modelVersion
        guard depth.isReady,
              depth.loadedBackend?.isRelativeAnchored == false,
              fittedScale.isFinite,
              (0.5...2.0).contains(fittedScale),
              holdoutMaxErrorM.isFinite, holdoutMaxErrorM >= 0,
              holdoutMaxErrorM <= 0.35,
              holdoutDistanceM.isFinite, holdoutDistanceM > 0,
              holdoutMaxErrorM / holdoutDistanceM <= 0.15,
              fitPointCount >= 3,
              !modelIdentity.isEmpty, modelIdentity != "none",
              modelIdentity == version else {
            depthScaleCalibrated = false
            depthScaleCalibratedModelVersion = nil
            depthScaleCalibrationEvidence = nil
            depth.setScale(depthScale, calibrated: false)
            return false
        }
        // 先撤銷再寫倍率/證據/identity，最後才開宣稱，避免
        // depthScale didSet 撤銷邏輯洗掉新宣稱；saveSettings
        // 只在宣稱成立時保存證據鍵（中途儲存會清鍵、最終
        // didSet 再成對寫回）。
        depthScaleCalibrated = false
        depthScaleCalibratedModelVersion = nil
        depthScale = fittedScale
        depthScaleCalibrationEvidence = (holdoutMaxErrorM,
                                         holdoutDistanceM,
                                         fitPointCount)
        depthScaleCalibratedModelVersion = version
        depthScaleCalibrated = true
        depth.setScale(fittedScale, calibrated: true)
        saveSettings()
        return true
    }

    /// 舊無參數入口保持不可宣稱（第5輪P1）：無擬合證據的
    /// 呼叫不可把 geometryCalibrated 打開冒充捲尺驗證。
    /// 校準流程須改用下方帶證據的入口（跨檔整合見報告）。
    func markGeometryCalibrated() {
        geometryCalibrated = false
        geometryCalibrationRecord = nil
        refreshSettingsSnapshot()
    }

    /// 幾何校準宣稱（帶證據驗證）：須同時給擬合出的
    /// tiltBias、holdout（未參與擬合的距離）最大誤差與
    /// 擬合點數；證據不合理（NaN、holdout 誤差 >0.35m 或
    /// >15%、點數 <3、bias 超出 ±10°）一律不宣稱。
    /// 通過才寫入 tiltBiasDeg 並宣稱；寫入 bias 時先撤銷
    /// 再宣稱，避免 didSet 撤銷邏輯把新宣稱洗掉。
    /// - Returns: 是否接受宣稱。
    @discardableResult
    func markGeometryCalibrated(tiltBiasDeg fittedBias: Double,
                                holdoutMaxErrorM: Double,
                                holdoutDistanceM: Double,
                                fitPointCount: Int) -> Bool {
        guard fittedBias.isFinite, abs(fittedBias) <= 10,
              holdoutMaxErrorM.isFinite, holdoutMaxErrorM >= 0,
              holdoutDistanceM.isFinite, holdoutDistanceM > 0,
              holdoutMaxErrorM <= 0.35,
              holdoutMaxErrorM / holdoutDistanceM <= 0.15,
              fitPointCount >= 3 else {
            geometryCalibrated = false
            return false
        }
        geometryCalibrated = false
        geometryCalibrationRecord = nil
        tiltBiasDeg = fittedBias
        // 紀錄以當下 FOV/高度為擬合基準；holdout 至少一個
        // 距離（holdoutDistanceM）已驗，sampleCount 記 1，
        // 不把 fitPointCount 冒充 holdout 點數。
        geometryCalibrationRecord = GeometryCalibration(
            tiltBiasDeg: fittedBias,
            longEdgeFovDeg: longEdgeFovDeg,
            phoneHeightM: phoneHeightM,
            holdoutMaxRelativeError:
                holdoutMaxErrorM / holdoutDistanceM,
            holdoutSampleCount: 1)
        geometryCalibrated = true
        saveSettings()
        return true
    }

    /// 明示撤銷深度校準宣稱（手動改倍率/清設定亦自動撤銷）。
    func revokeDepthScaleCalibration() {
        depthScaleCalibrated = false
        depthScaleCalibratedModelVersion = nil
        depthScaleCalibrationEvidence = nil
        depth.setScale(depthScale, calibrated: false)
    }

    /// FOV 知識狀態（P0 修復）：硬體 verified 值已知時焦距
    /// 直接以硬體值計算（GeometryConfig.hardwareLongEdgeFovDeg），
    /// 與設定值差多少都不影響計算，標 .hardwareVerified；
    /// 無硬體回報才用設定值 fallback，標 .assumed（未驗證、
    /// 降級＋不確定性加寬，publish 另擋方向）。舊版只比對
    /// 差 ≤5° 就標 verified、計算仍用設定 60°，標籤脫鉤。
    nonisolated static func fovKnowledge(
        hardwareFovDeg: Double?, configuredFovDeg: Double
    ) -> FOVKnowledge {
        _ = configuredFovDeg  // 設定值不進計算，僅無硬體時 fallback
        guard let hw = hardwareFovDeg, hw.isFinite,
              (30...100).contains(hw) else { return .assumed }
        return .hardwareVerified
    }
    var currentFovKnowledge: FOVKnowledge {
        Self.fovKnowledge(
            hardwareFovDeg: hardwareFovDeg,
            configuredFovDeg: geometryCalibrationRecord?
                .longEdgeFovDeg ?? longEdgeFovDeg)
    }

    /// 幾何校準有效宣稱：旗標＋有效紀錄（isVerified 且
    /// 高度未改）才成立；旗標 true 但紀錄缺失/失效一律
    /// false，不進幾何/lat 不確定性（fail-closed）。
    var effectiveGeometryCalibrated: Bool {
        guard geometryCalibrated,
              let rec = geometryCalibrationRecord,
              rec.isVerified else { return false }
        return abs(phoneHeightM - rec.phoneHeightM) <= 0.02
    }

    /// 幾何快照：串流為直向緩衝 720×1280（1280×720 preset 旋轉 90°）。
    private func geometrySnapshot(width: Double = 720, height: Double = 1280) -> GroundGeometry {
        var g = GroundGeometry(config: GeometryConfig(
            phoneHeightM: phoneHeightM, longEdgeFovDeg: longEdgeFovDeg,
            tiltBiasDeg: tiltBiasDeg,
            calibrated: effectiveGeometryCalibrated,
            calibration: geometryCalibrationRecord,
            fovKnowledge: currentFovKnowledge,
            hardwareLongEdgeFovDeg: hardwareFovDeg))
        g.streamWidth = width
        g.streamHeight = height
        return g
    }

    var hfovDeg: Double { geometrySnapshot().hfovDeg }
    var tiltValid: Bool {
        motionReady
            && geometrySnapshot().isTiltAccepted(rawTiltDeg: tiltDeg)
            && abs(rollDeg) <= GroundGeometry.maxRollDegForWarning
    }

    func prepare() {
        guard !prepared else { return }
        prepared = true
        let prepareStart = ProcessInfo.processInfo.systemUptime
        prepareUptime = prepareStart
        camera.onInterruption = { [weak self] interrupted, reason in
            Task { @MainActor in
                guard let self else { return }
                // 只在中斷開始 bump（在途舊幀 publish 時
                // generation 不符丟棄，不可蓋掉 notReady）；
                // 恢復（interrupted=false）不 bump——恢復後
                // 首幀是新 epoch 合格幀，bump 只會把恢復後
                // 已進推論的新幀誤殺、偵測再停擺一輪。
                if interrupted { self.bumpGeneration() }
                self.cameraInterrupted = interrupted
                self.refreshSettingsSnapshot()
                if interrupted {
                    // 中斷清軌跡（第3輪整合）：中斷前的 track/
                    // 未知確認/深度圖屬舊場景，恢復後不可沿用
                    // coasting 或湊確認——中斷期間人/物都可能
                    // 已移動，舊距離沿用是假警告或假安全。
                    // 清理排在 inferenceQueue 上，與在途
                    // processFrame 串行，不與推論競寫。
                    self.clearTrackingState(resetTrackIDs: false)
                    if self.isRunning {
                        self.applyNotReady(reason ?? "相機中斷")
                    }
                    // 背景續跑中相機真值脫鉤（中斷）：資格
                    // 即時撤銷並 suspend，不靠快取旗標續跑。
                    self.suspendIfBackgroundContinuationTruthLost()
                }
            }
        }
        // 預覽凍結接線：中斷/錯誤/啟動中/停止皆 true，launch 驗證
        // 串流真的在跑才 false。PreviewOverlay 讀 previewFrozen 遮罩，
        // 凍結幀不可冒充即時畫面（與 onInterruption 分開：啟動中
        // 預覽凍結但不該觸發暫停訊號）。
        camera.onPreviewInterrupted = { [weak self] frozen, _ in
            Task { @MainActor in
                guard let self else { return }
                // 同值不重寫 Published（避免 SwiftUI/bridge
                // 空轉）；凍結真值只來自串流層，PiP 層驗證
                // 失敗不經此路徑（見 CameraSession）。
                if self.previewFrozen != frozen {
                    self.previewFrozen = frozen
                }
                if frozen {
                    self.suspendIfBackgroundContinuationTruthLost()
                }
            }
        }
        // 接上偵測管線（第5輪整合）：帶 PTS/generation/
        // launchEpoch 的 stamped 幀 → 推論 queue（節流/丟幀
        // 在 handleFrame）；設定 onFrameStamped 後舊 onFrame
        // 不再交付，不重複推論。
        camera.onFrameStamped = { [weak self] buffer, info in
            self?.handleFrame(buffer, info: info)
        }
        // FOV 改讀驗證狀態：verified 才有硬體值可比對，
        // unknown 清舊值＋降級擋方向（publish 把關），
        // 不可把 nil 當相符。
        camera.onFieldOfViewStatus = { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                switch status {
                case .verified(let fov):
                    self.hardwareFovDeg = fov
                    self.fovStatusUnknown = false
                    self.fovUnknownReason = nil
                case .unknown(let reason):
                    self.hardwareFovDeg = nil
                    self.fovStatusUnknown = true
                    self.fovUnknownReason = reason
                }
                self.refreshSettingsSnapshot()
            }
        }
        // readiness（合格首幀驗證）併入 cameraReady；
        // ready→not-ready 且運行中立即降級，不等 watchdog。
        // 啟動中初始 false 不觸發暫停訊號（尚未 ready 過）。
        camera.onReadinessChanged = { [weak self] ready, reason, _, _ in
            Task { @MainActor in
                guard let self else { return }
                let wasReady = self.cameraReadyState
                if self.cameraReadyState != ready {
                    self.cameraReadyState = ready
                }
                self.cameraNotReadyReason = ready ? nil : reason
                if ready {
                    // ready 當下重評估：串流合格幀已驗證即
                    // 解除主預覽凍結，不受先前 latch/去重
                    // 阻擋；PiP 層驗證失敗不影響此解除
                    // （其資格另由 attachVerified 把關）。
                    if self.previewFrozen { self.previewFrozen = false }
                    self.updatePiPWarningBanner()
                } else {
                    if !self.previewFrozen { self.previewFrozen = true }
                    if wasReady, self.isRunning {
                        self.bumpGeneration()
                        self.applyNotReady(reason ?? "相機未就緒")
                    }
                    self.suspendIfBackgroundContinuationTruthLost()
                }
            }
        }
        // 回呼設完、start 前補收現況（勿運行中途呼叫，
        // 會清去重鍵重發中斷）。prepare 只執行一次，
        // 此處即 start 前的唯一補收點。
        camera.replayState()
        camera.prepare()
        // PiP 事件接線在 pipController() lazy 建立時完成
        // （預設關不建 controller）；生命週期觀察者在 init
        // 已裝，不依賴 prepare/ContentView 掛載。
        // F1：首次模型載入走背景派工，不在主執行緒同步
        // loadModels（全量 hash/compile/smoke/cpuOnly
        // 重試堵首幀被 watchdog 殺/全黑閃退）。ready
        // 先誠實清 false（不沿用任何殘留宣稱）、UI 先
        // 顯示，完成回呼 applyModelLoadResult 才依實體
        // isReady 更新狀態。已載入且後端相符（reload
        // 先行）只同步旗標不重載；在飛不重複派工
        // （dispatchModelLoad 派工當下亦清 false）。
        detectorReady = false
        depthReady = false
        if detector.isReady, depth.isReady,
           depth.loadedBackend == depthBackend {
            detectorReady = true
            detectorLoadFailure = nil
            depthReady = true
        } else if !modelRetryInFlight {
            dispatchModelLoad(origin: "prepare",
                              startupSafe: true)
        }
        // P0 #10：震動運行中失效（被系統停掉/播放失敗）立即回報降級，
        // 不等下一幀 publish 才撤綠；每幀 degraded 清單另持續呈現。
        haptics.setFailureHandler { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning, self.vibrationOn,
                      !self.haptics.isReady else { return }
                if self.state.level == .clear {
                    self.state.level = .degraded
                    self.state.bannerText = "⚠ 偵測中，但震動不可用，仍請自己看路"
                }
                if self.state.level >= .degraded,
                   !self.state.nearestSub.contains("震動不可用") {
                    self.state.nearestSub = [self.state.nearestSub,
                        "震動不可用，請靠聲音與畫面"]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                }
                if !self.degradedReasons.contains("震動不可用") {
                    self.degradedReasons.append("震動不可用")
                }
                self.updatePiPWarningBanner()   // 失效即同步浮窗
            }
        }
        // 送達確認失敗回報（第4輪C P0-2）：排程成功但實際
        // 沒響/被截斷時撤銷該通道送達紀錄，後續幀/watchdog
        // 只重播失敗通道；恢復訊號失敗則恢復 latch 待補發，
        // 不可 latch 已通知卻實際沒收到。
        haptics.setSignalFailureHandler { [weak self] kind in
            Task { @MainActor in
                self?.signalDeliveryFailed(kind, haptic: true)
            }
        }
        sound.onSignalDeliveryFailure = { [weak self] kind in
            Task { @MainActor in
                self?.signalDeliveryFailed(kind, haptic: false)
            }
        }
        if vibrationOn { haptics.prepare() }
        // 聲音運行中失效（音量歸零/來電中斷/路由變化）立即回報降級，
        // 不等下一幀 publish 才撤綠；每幀 degraded 清單另持續呈現。
        // 靜音/關閉警告聲音是使用者選擇，已有各自降級文案，不重複疊。
        sound.onDegradationChange = { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning, self.soundOn,
                      Date() >= self.mutedUntil,
                      let reason = self.sound.degradationReason else { return }
                if self.state.level == .clear {
                    self.state.level = .degraded
                    self.state.bannerText = "⚠ 偵測中，但警告聲音不可用，仍請自己看路"
                }
                // 音量0 定案不顯示：nearestSub 只 append
                // 可見段（音量過低照顯示）；degradedReasons
                // 本體照進，安全判定/VO 短句讀未濾來源。
                let visibleReason = HiddenDegradedDisplay
                    .visibleText(reason)
                if self.state.level >= .degraded,
                   !visibleReason.isEmpty,
                   !self.state.nearestSub.contains("警告聲音") {
                    self.state.nearestSub = [
                        HiddenDegradedDisplay
                            .visibleText(self.state.nearestSub),
                        visibleReason]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                }
                if !self.degradedReasons.contains(reason) {
                    self.degradedReasons.append(reason)
                }
                self.updatePiPWarningBanner()   // 失效即同步浮窗
            }
        }
        if !detectorReady {
            // 載入中與載入失敗分明：背景載入未完成只
            // 誠實標載入中，不宣稱失敗、更不宣稱就緒。
            state.bannerText = modelRetryInFlight
                ? "⚠ 辨識模型載入中，無法確認前方是否安全"
                : "⚠ 辨識模型未載入，無法確認前方是否安全"
            state.nearestSub = modelRetryInFlight
                ? "模型背景載入中，不會假裝能偵測"
                : "模型載入失敗"
                    + (detectorLoadFailure.map { "（\($0)）" } ?? "")
                    + "，不會假裝能偵測"
            updatePiPWarningBanner()
        }
        let prepareMs = Int(
            (ProcessInfo.processInfo.systemUptime
                - prepareStart) * 1000)
        let line = "prepare timing prepareMs=\(prepareMs)"
            + " modelLoadInFlight=\(modelRetryInFlight)"
            + " detectorReady=\(detectorReady)"
            + " depthReady=\(depthReady)"
        Self.log.info("\(line, privacy: .public)")
        WebDiagnostics.shared.log(line)
    }

    /// stop/start 姿態清理（P0）：舊 session 的樣本環與
    /// tilt/roll/yaw/轉速一律作廢。快速重啟時首幀 PTS 與
    /// 舊樣本相距可 <0.3 秒、motion 年齡亦 <1 秒，若不清
    /// 會以停止前姿態通過同步/傾角閘門發布 clear/方向。
    /// 清後 motionSamples 空（首幀走陀螺儀不同步降級）、
    /// tilt=0 不過傾角閘門、blindZone=99 fail-closed，
    /// 新姿態樣本到達前不給綠/方向；發布節流歸零使
    /// 首筆新樣本立即發布不被節流擋下。
    private func clearPostureForSessionChange() {
        // 世代遞增作廢已排隊的舊 handler（motionQueue 上）：
        // stop 後排隊樣本不得在清理後又寫回姿態，快速
        // restart 後亦不得寫入新 session（新註冊另遞增）。
        motionLock.lock()
        motionSessionGeneration += 1
        motionSamples = []
        lastMotionAtUptime = -.infinity
        motionYawDeg = nil
        motionYawRateDegPerSec = 0
        lastYawSampleUptime = -.infinity
        lastYawSampleDeg = nil
        lastGyroPublishUptime = -.infinity
        lastGyroPublishTilt = .nan
        pdr.resetEpoch()
        motionLock.unlock()
        retainedGhosts = []
        tiltDeg = 0
        rollDeg = 0
        yawDeg = nil
        tiltInRange = false
        motionReady = false
        blindZoneM = 99
    }

    func start() {
        // 引擎層前景把關（P0-1）：applicationState 非 .active
        // 一律拒絕新啟動——suspend 後背景排隊的 JS start 在
        // voip 保活下真送達，也不可在背景重啟相機/偵測，
        // 回前景形同自動恢復。唯一例外是延續：前景已啟動
        // 且 PiP 武裝/顯示、多工相機啟用成功的背景續跑，
        // start 只回 no-op 保持運行，不重啟也不 suspend。
        // 拒絕時誠實標未啟動、不排隊到回前景自動執行，
        // 須使用者回前景手動重新啟動。
        guard UIApplication.shared.applicationState == .active else {
            if isRunning, pipBackgroundContinuationEligible {
                return   // 背景續跑延續中：不重啟、不暫停
            }
            if isRunning {
                // 偵測竟在非前景運行（suspend 漏接）：立即
                // suspend；授權未決定期間的 inactive 例外，
                // 不誤殺授權對話框啟動流程。
                if UIApplication.shared.applicationState == .background
                    || AVCaptureDevice.authorizationStatus(for: .video)
                        != .notDetermined {
                    suspendForBackground()
                }
            } else {
                degradedReasons = ["App 不在前景，偵測未啟動"]
                directionBlockedReasons = ["App 不在前景，偵測未啟動"]
                state = WarningState(
                    level: .notReady,
                    bannerText: "⚠ App 不在前景，偵測未啟動，無法確認前方是否安全",
                    nearestArrow: "?", nearestTitle: "偵測未啟動",
                    nearestDistance: "",
                    nearestSub: "回到 App 後請手動重新啟動鏡頭",
                    gateReady: false, modeLabel: "已暫停")
                updatePiPWarningBanner()
            }
            return
        }
        // 引擎層冪等：已在跑重複 start 不重啟相機/watchdog/
        // generation（handler 檢查之外的縱深防禦）。
        guard !isRunning else { return }
        // A8b 引擎層零警告通道閘（handler/JS/原生備援共用）：
        // 雙關或靜音＋震動關拒啟動，誠實標未啟動。
        guard vibrationOn || (soundOn && !muted) else {
            degradedReasons = ["聲音與震動皆不可用，零警告通道，偵測未啟動"]
            directionBlockedReasons = degradedReasons
            state = WarningState(
                level: .notReady,
                bannerText: "⚠ 零警告通道，偵測未啟動，無法確認前方是否安全",
                nearestArrow: "?", nearestTitle: "偵測未啟動",
                nearestDistance: "",
                nearestSub: "請至少開啟聲音或震動（靜音中請取消靜音或開啟震動）",
                gateReady: false, modeLabel: "已暫停")
            updatePiPWarningBanner()
            return
        }
        prepare()
        // 使用者啟動偵測 = 介面已呈現：開延後模型
        // 工作閘門（staging 偵測中仍不搶 ANE），但
        // 不在此換模型跑 smoke，待停止後補（v1.42）。
        noteInterfaceReadyForModelWork(
            dispatchDeferredSmoke: false)
        // start 前核對 selected≠actual（偵測中切換、閒置
        // 切換被在飛載入排隊、或上次載入失敗未就緒）：
        // 補重載不被吞——閒置立即派工，在飛則排隊完成
        // 後補上（換版窗口 publish 誠實暫停，不拿舊
        // 後端冒充選擇後端服役整輪）。ARKit 模式深度
        // 暫停，不在此換版，下次一般 start 再核對。
        if !arWallEnabled,
           depth.loadedBackend != depthBackend {
            reloadModelsFromStoreIfIdle()
        } else if !arWallEnabled, !modelRetryInFlight,
                  !detectorReady
                    || (depthOn && !depthReady) {
            // F1：啟動偵測時模型未 ready（prepare 背景
            // 載入失敗/未派工）只背景補派工、誠實降級
            // 等待，不同步堵主執行緒；在飛不重複派工，
            // 完成回呼更新 ready，watchdog 另節流重試。
            dispatchModelLoad(origin: "start")
        }
        camera.prepare()   // 授權後重試組裝（prepare 成功才 latch）
        // P0 #10：prepare latch 後震動偶發失敗永不重試是假通道；
        // 每次 start 重試重建（健康時 no-op），仍失敗由 degraded 呈現。
        // 通道依開關啟停（第4輪C P0-1）：關閉的通道明確
        // stop，不在背景自癒/duck；開啟者 prepare 重試
        // （中斷結束/偶發失敗後恢復，健康時 no-op）。
        // prepare 會取消延遲 stop（切背景暫停訊號未播完
        // 就回前景重啟，不截斷也不誤停）。
        if vibrationOn { haptics.prepare() } else { haptics.stop() }
        if soundOn { sound.prepare() } else { sound.stop() }
        if !previewFrozen { previewFrozen = true }   // 串流驗證前先遮罩
        lastDangerAt = .distantPast
        // P0 #7：新 session 新 generation，stop 前在途的舊幀即使在
        // restart 後才推論完，也不可把舊 clear 發布進新 session。
        bumpGeneration()
        // 在途（可能卡死）推論放棄換新 queue，不堵新 session。
        abandonInferenceForSessionChange()
        // 首筆新傾角樣本前不沿用舊姿態（見 helper）：樣本環/
        // tilt/roll/yaw 全清，新姿態到達前不給綠/方向。
        // 之後 motion 寬限只供 watchdog 不誤重啟陀螺儀，
        // 發布仍被空樣本環與 tilt=0 閘門擋下。
        clearPostureForSessionChange()
        // P0 #9：新 session 重新武裝暫停訊號；正常啟動（等待第一幀）
        // 不發聲，只有真的轉入暫停/未就緒才發，恢復才有對應訊號。
        // 切背景未送達 latch 還原（第5輪整合）：背景暫停
        // 訊號被截斷/失敗者，回前景不假裝已送達；還原後
        // 由 publish gateReady 穩定補發恢復訊號（不在此
        // 發暫停訊號——使用者已回來重啟）。無背景 pending
        // 才全新武裝。
        if let pending = backgroundPendingSignal {
            pausedSignalActive = pending.active
            pausedUndelivered = pending.undelivered
            pausedHapticDelivered = pending.pausedHaptic
            pausedSoundDelivered = pending.pausedSound
            resumeHapticDelivered = pending.resumeHaptic
            resumeSoundDelivered = pending.resumeSound
            backgroundPendingSignal = nil
        } else {
            pausedSignalActive = false
            pausedUndelivered = false
            pausedHapticDelivered = false
            pausedSoundDelivered = false
            resumeHapticDelivered = false
            resumeSoundDelivered = false
        }
        resumePendingSince = nil
        // 新 session 訊號節流歸零：上一 session 的嘗試時刻
        // 不可讓本 session 第一次暫停訊號被節流吞掉。
        lastPausedSignalAttemptAt = .distantPast
        lastResumeSignalAttemptAt = .distantPast
        degradedReasons = ["偵測啟動中，等待第一幀結果"]
        directionBlockedReasons = ["偵測啟動中"]
        warnTargetId = nil; nearestId = nil
        // 武裝前先把 state 定版為啟動中降級：arm 後補送
        // 橫幅讀的是當下 state，舊 session 的 clear/
        // caution/danger（快速重啟時年齡甚至未過期）不可
        // 被送進新浮窗冒充本輪結果。
        state = WarningState(level: .degraded,
                             bannerText: "⚠ 偵測啟動中，等待第一幀結果",
                             nearestArrow: "?", nearestTitle: "無法確認前方",
                             nearestDistance: "", nearestSub: "等待偵測結果",
                             gateReady: false, modeLabel: "啟動中")
        startMotion()
        // 偵測啟動同一 defer 入口：road 與 auto-speed
        // 授權未決定只登記 pending，偵測中不跳框
        // （含 pedometer，SpeedFusion start 內閘門
        // 背靠）；停止尾段 redeem 一次一框。
        authorizationCoordinator.handle(
            .detectionStarted, context: authorizationContext)
        if autoSpeedEnabled { speedFusion.start() }
        if roadAheadEnabled {
            roadAheadService.start()
        }
        // PiP 開啟時在 camera.start() 前先送多工相機啟用
        // （camera queue 串行，旗標在 startRunning 前套用，
        // 無運行中切換的串流重啟空窗）；completion 回報
        // 成功後才 attach preview 並取得背景續跑資格，
        // 武裝在 isRunning 後由 armPiPIfEnabled 完成。
        if pipEnabled {
            // 新一輪 start 是 attach 重試預算的重置點
            // （anchorHosted/arm 不重置，見各函式）。
            pipAttachRetryAttempts = 0
            cancelPiPAttachRetry()
            preparePiPBackgroundContinuation(allowBeforeRunning: true)
        }
        if arWallEnabled {
            // ARKit 牆面模式：ARSession 獨佔鏡頭，不啟動
            // AVCapture/YOLO/PiP/watchdog（幀管線未跑，
            // watchdog 會誤判停擺）。狀態誠實標示互斥。
            isRunning = true
            refreshSettingsSnapshot()
            degradedReasons = ["ARKit 牆面模式：YOLO/深度/PiP 已暫停，未偵測到平面不代表無牆"]
            directionBlockedReasons = degradedReasons
            noteDetectionRunningState(true)
            arWallSessionActive = true
            arWallTrackingNormal = false
            arWallLastReadingUptime = nil
            arWall.onReading = { [weak self] reading in
                self?.handleARWallReading(reading)
            }
            arWall.start()
            return
        }
        camera.start()
        isRunning = true
        noteDetectionRunningState(true)
        refreshSettingsSnapshot()
        // PiP 開關開啟才武裝浮窗（關閉時完全不建 controller）；
        // armPiPIfEnabled 先啟用多工相機、attach PiP preview
        // layer 再武裝，不支援多工相機只降級文案（切背景
        // 暫停），不影響偵測啟動流程。上次的 failed/
        // dismissed 在此清除重試。
        pipBackgroundContinuationActive = false
        if pipEnabled {
            pipPhase = .idle
            pipFailureReason = nil
            pipUnconfirmedActiveGeneration = nil
            pipArmedForBackgroundSuspend = false
            cancelPiPNoStartWatchdog()
            armPiPIfEnabled()
        } else if pipPhase != .idle || pipFailureReason != nil {
            forceClearPiPState()   // 關閉狀態下不留 armed 洩漏
        }
        // 首幀寬限起算點（此時 state 為啟動中 degraded，非綠）。
        lastPublishCaptureUptime = ProcessInfo.processInfo.systemUptime
        setMotionGraceUptime()   // 陀螺儀首筆資料寬限（uptime），之後靠 watchdog
        watchdog?.invalidate()
        // P0 #7：0.25 秒檢查、最後幀擷取後 1.2 秒無新幀即降級
        // （舊版以發布時刻起算，0.7 秒舊幀再續命 1.2–1.45 秒，
        // 舊 clear 殘留約 2–2.15 秒）。已是 notReady 不重複
        // apply，否則 state 年齡錨點一直刷新、payload 年齡被洗白。
        // .common modes：捲動/手勢 tracking 期間 watchdog
        // 照常 tick，不因 runloop mode 切換停擺降級。
        let watchdogTimer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                // fail-closed 週期性重查（不只 PiP 事件當下）：
                // 真背景且 PiP 背景續跑資格不齊備立即 suspend；
                // 例外一是相機授權未決定期間的 inactive
                // （授權對話框，尚無舊 clear 可殘留），此時
                // 不做降級/相機/陀螺儀重啟，避免誤殺啟動流程。
                // 例外二是 PiP 背景續跑資格齊備（武裝/顯示＋
                // 多工相機啟用成功）：不 suspend，落入下方
                // 正常停擺/降級檢查，背景續跑同受 watchdog
                // 誠實降級（無新幀 applyNotReady＋橫幅更新）。
                // A3：inactive 寬限（截圖/控制中心等，最長
                // 8 秒）只延後 suspend、不延後降級——舊版在此
                // 直接 return，寬限內相機 stall 時幀過期也
                // 不降級、不發暫停訊號，舊 clear 殘留至寬限
                // 到期。寬限內照常落入下方停擺檢查：幀齡
                // >1.2 秒即 applyNotReady 使舊 clear 失效並
                // 發暫停訊號；幀持續進來則不觸發任何降級，
                // 截圖短暫 inactive 不中斷偵測。僅硬體/管線
                // 重啟（相機/陀螺儀/推論自癒/模型通道重試）
                // 在寬限內暫緩且不吃節流名額，回 active 後
                // 下一 tick 立即補做，避免 inactive 期間重啟
                // 相機製造空窗。
                var inInactiveGrace = false
                if UIApplication.shared.applicationState != .active,
                   !self.pipBackgroundContinuationEligible {
                    if UIApplication.shared.applicationState == .background {
                        self.suspendForBackground()   // 真背景立即停
                        return
                    }
                    guard AVCaptureDevice.authorizationStatus(for: .video)
                            != .notDetermined else { return }
                    if self.inactiveGraceWork == nil {
                        // inactive 走寬限（截圖/短暫中斷不立即停）；
                        // 無寬限排程者（授權剛決定等）在此補排，
                        // 到期仍 inactive 才 suspend。
                        self.scheduleInactiveGrace(
                            seconds: Self.inactiveGraceSeconds)
                        guard self.isRunning else { return }
                    }
                    inInactiveGrace = true
                }
                let now = Date()
                // 橫幅過期週期重送（0.25 秒 watchdog）：publish
                // 停擺但尚未達 1.2 秒 applyNotReady 門檻時，
                // PiP 橫幅也須在 state 年齡 >0.7 秒即降級，
                // 不停在舊 clear/caution/danger 等級顏色。
                if self.stateAgeMs > 700 {
                    self.updatePiPWarningBanner()
                }
                // 推論卡死自癒：busy 逾時先降級再重建管線
                // （退避/放棄上限在 healInferenceIfStalled 內），
                // 不再只降級＋重啟相機等永久沉默。A3：寬限內
                // 只降級（下方幀過期分支）不重建管線，回
                // active 後再自癒。
                if !inInactiveGrace {
                    self.healInferenceIfStalled()
                }
                // 重試不可因已降級就停（第2輪A P1-19）：舊版
                // level == .notReady 直接 return，相機只重啟一次、
                // 模型載入失敗永不重試，暫時性故障變永久降級。
                // applyNotReady 同文案不重寫 state，年齡不被洗白。
                // 獨立分支（第5輪P1）：舊 else-if 使 publish
                // 停擺時陀螺儀重啟永遠不可達（兩者常同時停）。
                // 相機/陀螺儀各自節流重試，互不吃名額。
                if ProcessInfo.processInfo.systemUptime
                    - self.lastPublishCaptureUptime > 1.2 {
                    if self.state.level != .notReady {
                        self.applyNotReady("偵測中斷，等待新結果")
                    }
                    // A3：寬限內只降級不重啟相機，且不更新
                    // 節流時刻，回 active 後立即補重啟。
                    if !inInactiveGrace,
                       now.timeIntervalSince(self.lastCameraRestartAt) > 5 {
                        self.lastCameraRestartAt = now
                        self.camera.restartIfStalled()
                    }
                }
                if self.motionAgeSeconds() > 1 {
                    if self.state.level != .notReady {
                        self.applyNotReady("陀螺儀無資料，警告暫停")
                    }
                    // A3：同相機，寬限內只降級不重啟陀螺儀。
                    // 重啟先 stop 再 start（startMotion 內
                    // 亦然）：只 start 不 stop 時舊註冊可能
                    // 仍在派送/新註冊被系統忽略，停擺不解。
                    if !inInactiveGrace,
                       now.timeIntervalSince(self.lastMotionRestartAt) > 5 {
                        self.lastMotionRestartAt = now
                        self.motion.stopDeviceMotionUpdates()
                        self.startMotion()
                    }
                }
                // watchdog 無重試修復：即使 publish 還新鮮，
                // 深度長時間無新圖（退避/卡死）也主動檢查——
                // 深度排程靠新幀驅動，幀停時此處至少把狀態
                // 誠實降級（applyNotReady 上方已做）並重試
                // 相機；模型/通道重試在下方 10 秒節流段。
                // 未送達暫停訊號重試（第4輪C P1）：notReady 且
                // 無新幀時 applyNotReady 不再被呼叫（同文案不
                // 重寫），舊版未送達訊號永不重試——使用者取消
                // 靜音/開啟通道後仍沉默。watchdog 每 0.25 秒
                // 檢查，實際重試受 signalPausedIfNeeded 的
                // 2 秒節流與逐通道送達紀錄把關，不轟炸。
                if self.pausedUndelivered, !self.state.gateReady {
                    self.signalPausedIfNeeded()
                }
                // 模型/通道載入失敗定期重試（10 秒節流）：
                // prepare 的 latch 不可讓偶發失敗永久化。
                // A3：寬限內暫緩重試且不吃節流名額（降級與
                // 未送達暫停訊號重試上方已照常執行）。
                if !inInactiveGrace,
                   (!self.detectorReady || (self.depthOn && !self.depthReady)
                    || (self.vibrationOn && !self.haptics.isReady)
                    || (self.soundOn && !self.sound.isReady)),
                   now.timeIntervalSince(self.lastModelRetryAt) > 10 {
                    self.lastModelRetryAt = now
                    // 模型重載（compileModel 可能數秒）不可在主
                    // 執行緒跑（第4輪A P1-4）：背景載入、完成回
                    // 主執行緒更新 ready；進行中不重複派工。
                    if (!self.detectorReady
                        || (self.depthOn && !self.depthReady)),
                       !self.modelRetryInFlight {
                        // 世代號由 loadModels 載入前捕捉並
                        // 隨結果回傳 apply 核對，不在此
                        // 完成後讀當下世代。
                        self.dispatchModelLoad(
                            needDetector: !self.detectorReady,
                            needDepth: self.depthOn
                                && !self.depthReady)
                    }
                    if self.vibrationOn, !self.haptics.isReady {
                        self.haptics.prepare()
                    }
                    if self.soundOn, !self.sound.isReady,
                       now >= self.mutedUntil {
                        self.sound.prepare()
                    }
                }
            }
        }
        RunLoop.main.add(watchdogTimer, forMode: .common)
        watchdog = watchdogTimer
        if !detectorReady {
            applyNotReady(modelRetryInFlight
                ? "辨識模型載入中"
                : "辨識模型未載入"
                    + (detectorLoadFailure.map { "：\($0)" } ?? ""))
        } else {
            state = WarningState(level: .degraded,
                                 bannerText: "⚠ 偵測啟動中，等待第一幀結果",
                                 nearestArrow: "?", nearestTitle: "無法確認前方",
                                 nearestDistance: "", nearestSub: "等待偵測結果",
                                 gateReady: false, modeLabel: "啟動中")
            updatePiPWarningBanner()
        }
    }

    /// 停止偵測。`preservePiPForBackground` 只供切背景 suspend
    /// 路徑（背景續跑資格不成立或浮窗收起/失敗時）：偵測/
    /// 相機/聲震照停，多工相機停用、PiP preview detach
    /// （不留凍結幀），但 PiP 武裝/浮窗保留顯示暫停卡片；
    /// 手動停止（預設）一律解除武裝並收窗，之後切背景不
    /// 浮起。兩條路徑的偵測 fail-closed 語意相同，停止後
    /// PiP 不延續、不恢復偵測。
    /// ARKit 牆面讀數處理：<1.5m danger 停下（聲震走既有
    /// 通道與 gate，靜音只擋聲音）；1.5–2.5m caution 顯示；
    /// 未找到/受限一律 degraded，永不給綠。
    private func handleARWallReading(_ reading: ARKitWallDetector.Reading) {
        guard isRunning, arWallSessionActive else { return }
        arWallStatusText = reading.statusText
        arWallDistanceM = reading.forwardM
        arWallTrackingNormal = reading.trackingNormal
        if reading.isFrameReading {
            arWallLastReadingUptime =
                ProcessInfo.processInfo.systemUptime
        }
        if let dist = reading.forwardM {
            let danger = dist < 1.5 || (arWallDangerActive && dist < 1.8)
            arWallDangerActive = danger
            let level: WarningLevel = danger ? .danger : (dist <= 2.5 ? .caution : .degraded)
            // 雷達尺寸 = planeExtent 實測寬×高（同空間比例），
            // 中心 = extent 中心 lat；不再用走廊裁切寬（上限
            // 1.2m）冒充牆面大小。planeExtent 是已偵測到的
            // 範圍，牆面實際可能更大，widthTruncated 保留。
            let planeW = min(max(reading.planeWidthM, 0.3), 12.0)
            let planeH = min(max(reading.planeHeightM, 0.3), 12.0)
            obstacles = [Obstacle(
                id: "arkit-wall", label: "前方牆面",
                superClass: .static, dist: dist,
                lat: reading.centerLatM,
                bearing: atan2(reading.centerLatM, dist) * 180 / .pi,
                level: level, inCorridor: true,
                tooClose: dist < 0.8, depthUnknown: false,
                distText: String(format: "約 %.1f 公尺", dist),
                distRangeText: "", ttcText: "",
                srcText: "ARKit 平面偵測",
                halfWidth: max(0.6, planeW / 2),
                widthM: planeW, heightM: planeH,
                widthTruncated: true, blocksAhead: true)]
            state = WarningState(
                level: level,
                bannerText: danger
                    ? String(format: "⚠ 前方疑似牆面約 %.1f 公尺，請停下", dist)
                    : String(format: "前方疑似牆面約 %.1f 公尺", dist),
                nearestArrow: "↑", nearestTitle: "前方牆面",
                nearestDistance: String(format: "約 %.1f 公尺", dist),
                nearestSub: String(
                    format: "ARKit 牆面模式：寬 %.1f × 高 %.1f 公尺；YOLO/深度已暫停；素面牆/玻璃可能漏檢",
                    reading.planeWidthM, reading.planeHeightM),
                gateReady: false, modeLabel: "ARKit 牆面")
            if danger || dist <= 2.5 {
                if vibrationOn { haptics.warn(level: level, direction: "stop") }
                if soundOn, !muted { sound.warn(level: level, direction: "stop") }
            }
        } else {
            arWallDangerActive = false
            obstacles = []
            sideWalls = SideWallDetector.Pair()
            state = WarningState(
                level: .degraded,
                bannerText: "⚠ \(reading.statusText)，無法確認前方是否安全",
                nearestArrow: "?", nearestTitle: "牆面偵測中",
                nearestDistance: "",
                nearestSub: "ARKit 牆面模式：YOLO/深度已暫停；未找到平面不代表無牆",
                gateReady: false, modeLabel: "ARKit 牆面")
        }
        updatePiPWarningBanner()
    }

    func stop(preservePiPForBackground: Bool = false) {
        cancelInactiveGrace()
        // 引擎層冪等：未在跑重複 stop 不 bump generation/
        // 不洗狀態文案；只做 PiP 收尾（手動停止解除武裝
        // 清 armed 洩漏、背景保留路徑 refresh 暫停卡片），
        // failed/dismissed 文案保留。
        guard isRunning else {
            noteDetectionRunningState(false)
            speedFusion.stop()
            roadAheadService.stop()
            // 未在跑重複 stop 亦清姿態：殘留樣本/tilt 不可
            // 在下次快速 start 冒充新姿態（start 另再清一次）。
            pipBackgroundContinuationActive = false
            cancelPiPAnchorRetry()
            teardownPiPBackgroundContinuation()
            clearPostureForSessionChange()
            if preservePiPForBackground {
                if pipPhase == .armed || pipPhase == .active {
                    pip?.refreshPausedCard()
                }
            } else {
                disarmPiP()
            }
            redeemAuthorizationIfIdle()
            return
        }
        bumpGeneration()   // P0 #7：在途舊幀不可在 stop/restart 後發布
        abandonInferenceForSessionChange()   // 在途推論放棄換新 queue
        pipBackgroundContinuationActive = false
        speedFusion.stop()
        roadAheadService.stop()
        arWall.stop()
        arWallDistanceM = nil
        arWallDangerActive = false
        arWallTrackingNormal = false
        arWallLastReadingUptime = nil
        arWallSessionActive = false
        camera.stop()
        // 偵測停止即停用多工相機並 detach PiP preview：
        // camera.stop 已先排入 camera queue，旗標停用在
        // 串流停止後執行，不凍結運行中串流。
        teardownPiPBackgroundContinuation(applyFlagNow: true)
        if preservePiPForBackground {
            // 浮窗內容定版為當下暫停卡片（非凍結幀）；lazy
            // controller 未建立時不為 refresh 而建立。
            pip?.refreshPausedCard()
        } else {
            disarmPiP()
        }
        motion.stopDeviceMotionUpdates()
        watchdog?.invalidate(); watchdog = nil
        // 停聲震（第4輪C P0-1）：聲音停 engine/釋放 session
        // （音樂恢復）；震動停 engine/自癒，之後不自行復活。
        // 切背景路徑先發暫停訊號再進此處，兩通道 stop 都對
        // 在播訊號延遲 teardown，不截斷背景暫停訊號。
        sound.stop()
        haptics.stop()
        if !previewFrozen { previewFrozen = true }   // 串流已停，維持遮罩
        lastDangerAt = .distantPast
        isRunning = false
        // 停止偵測觸發 retained staging deferred retry。
        noteDetectionRunningState(false)
        refreshSettingsSnapshot()
        // 使用者主動停止/切背景（suspendForBackground 走 stop）不發
        // 暫停或恢復訊號：停止是使用者自己的動作，不是警告失效。
        pausedSignalActive = false
        pausedUndelivered = false
        pausedHapticDelivered = false
        pausedSoundDelivered = false
        resumeHapticDelivered = false
        resumeSoundDelivered = false
        resumePendingSince = nil
        lastPausedSignalAttemptAt = .distantPast
        lastResumeSignalAttemptAt = .distantPast
        // 姿態全清（樣本環/tilt/roll/yaw/轉速）：快速重啟
        // 首幀不可用停止前姿態發布 clear/方向。
        clearPostureForSessionChange()
        webSettingsOpen = false
        obstacles = []
        sideWalls = SideWallDetector.Pair()
        degradedReasons = ["尚未開始偵測"]
        directionBlockedReasons = ["尚未開始偵測"]
        warnTargetId = nil; nearestId = nil
        lastDepthCaptureT = nil
        cameraReadyState = false
        // 使用者主動停止不補發訊號；切背景路徑在 stop()
        // 之後另存 backgroundPendingSignal，不受此清影響。
        backgroundPendingSignal = nil
        state = WarningState()
        cancelPiPAnchorRetry()
        updatePiPWarningBanner()   // 保留浮窗時送降級，不停舊等級
        clearDirectionLock()
        clearTrackingState(resetTrackIDs: true)
        // 偵測中切換深度後端：停止後立即重載，下次啟動
        // 即新後端（文案承諾）。
        if depth.loadedBackend != depthBackend {
            reloadModelsFromStoreIfIdle()
        } else {
            // 停止偵測 = 使用者已與介面互動：開延後
            // 模型工作閘門並補未確認元件 smoke 確認
            // （序列化，不與 staging 並行，v1.42）。
            noteInterfaceReadyForModelWork(
                dispatchDeferredSmoke:
                    UIApplication.shared.applicationState
                        == .active)
        }
        // 偵測已完全停止才兌現延後授權（背景 suspend
        // 時 applicationState 非 active，helper 保留
        // pending 至回前景，不在背景跳框）。
        redeemAuthorizationIfIdle()
    }

    /// 清全部追蹤/深度快取狀態（stop 與相機中斷共用）。
    /// 深度快照（圖＋擷取姿態）/退避一併清，舊圖不可帶進
    /// 下次啟動或中斷恢復後；在途深度推論由 generation
    /// 把關，完成時發現已 bump 就丟棄（但仍清 depthInFlight，
    /// 見 scheduleDepthIfDue）。軌跡清理排 inferenceQueue
    /// 與 processFrame 串行；中斷時不重置 nextTrackID，
    /// 避免恢復後新 track 與中斷前 id 重用混淆。
    private func clearTrackingState(resetTrackIDs: Bool) {
        depthLock.lock()
        lastDepthSnapshot = nil
        depthFailures = 0; nextDepthAttemptAt = 0
        // 在途嘗試作廢（P1-12）：序號遞增使其晚完成被擋，
        // inFlight 清除；但 depthPhysicalInFlight 不清——舊
        // prediction 物理返回前新 session 不可再疊一張。
        depthAttemptID += 1
        depthInFlight = false
        depthLock.unlock()
        // queue 可能已被自癒換新：鎖內快照現行 queue 再派工。
        busyLock.lock()
        let queue = inferenceQueue
        busyLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.tracks = []
            if resetTrackIDs { self.nextTrackID = 1 }
            self.unknownTracks = []
            self.unknownCoast = []
            self.unknownCached = []
            self.unknownScanSaturated = false
            self.unknownLaneUnevaluableLeft = false
            self.unknownLaneUnevaluableRight = false
            self.unknownSidePlaneBlockedLeft = false
            self.unknownSidePlaneBlockedRight = false
            self.unknownDropOffUnevaluable = false
            self.unknownScannedCaptureT = -1
            self.sideWallTracker.reset()
            self.sideWallSmoothed = SideWallDetector.Pair()
            self.pendingEntries = []
            self.unknownCoverageBands = []
            self.unknownMaxContinuousUnknownM = 0
            self.unknownMaxContinuousUnknownLane = nil
            self.unknownRejectedWideLaneBlock = false
            self.unknownSaturatedNear = false
            self.lastDetectionGeneration = nil
            self.lastDetectionScorePath = nil
            self.unknownConfirmation.reset(generation: 0)
            self.frameTimes = []   // fps 不跨 session 沿用（P1-5）
        }
    }

    /// P0：切到背景且 PiP 背景續跑資格不成立時必須停偵測
    /// 並清掉殘留等級，否則回前景/鎖屏前畫面殘留綠色 clear
    /// 是假安全。不自動恢復，回前景由使用者重新啟動，誠實
    /// 標示。資格齊備（開關開＋前景已啟動偵測＋PiP 武裝/
    /// 顯示＋多工相機啟用成功）才不 suspend，相機/推論/
    /// 聲震在背景繼續、橫幅隨 publish 更新；浮窗收起/失敗/
    /// 未浮起由事件與 watchdog 以 force 立即走本路徑停止，
    /// 不無浮窗背景續跑。
    /// 切 inactive（鎖屏/來電/控制中心）：已在偵測中才暫停，
    /// 授權對話框期間的 inactive 不誤殺啟動流程（P0-10）。
    func suspendForInactive() {
        // inactive 寬限期：截圖系統畫面/控制中心/來電橫幅等
        // 短暫中斷不立即暫停；寬限內回 active 取消（見
        // handleReturnToForeground），逾期仍非 active 才
        // suspend。真背景不經此路徑（didEnterBackground
        // 立即處理），鎖屏會進 background 亦立即停。
        // 授權未決定期間例外不變。
        guard isRunning else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video)
            != .notDetermined else { return }
        if pipBackgroundContinuationEligible { return }
        scheduleInactiveGrace(
            seconds: Self.inactiveGraceSeconds)
    }

    private func scheduleInactiveGrace(seconds: TimeInterval) {
        // 不縮短既有期限（截圖延長後 resign 晚到不覆寫回 3 秒）；
        // 總寬限上限 8 秒，連續截圖不可無限延長。
        let now = ProcessInfo.processInfo.systemUptime
        if inactiveGraceWork == nil {
            inactiveGraceStartedAt = now
            inactiveGraceDeadline = 0
        }
        let deadline = min(
            max(inactiveGraceDeadline, now + seconds),
            inactiveGraceStartedAt + 8)
        guard deadline > now else {
            suspendForBackground()
            return
        }
        inactiveGraceDeadline = deadline
        inactiveGraceWork?.cancel()
        inactiveGraceGeneration += 1
        let generation = inactiveGraceGeneration
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      generation == self.inactiveGraceGeneration
                else { return }
                self.inactiveGraceWork = nil
                self.inactiveGraceDeadline = 0
                guard self.isRunning,
                      UIApplication.shared.applicationState != .active,
                      AVCaptureDevice.authorizationStatus(for: .video)
                        != .notDetermined,
                      !self.pipBackgroundContinuationEligible
                else { return }
                self.suspendForBackground()
            }
        }
        inactiveGraceWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (deadline - now), execute: work)
    }

    /// 截圖延長寬限：截圖當下若偵測中，給系統截圖 UI
    /// 足夠時間消失並回 active，不停偵測。
    private func extendInactiveGraceForScreenshot() {
        guard isRunning,
              UIApplication.shared.applicationState != .active
                || inactiveGraceWork != nil,
              !pipBackgroundContinuationEligible else { return }
        scheduleInactiveGrace(
            seconds: Self.screenshotGraceSeconds)
    }

    private func cancelInactiveGrace() {
        inactiveGraceGeneration += 1
        inactiveGraceWork?.cancel()
        inactiveGraceWork = nil
        inactiveGraceDeadline = 0
    }

    /// 進背景（init 觀察者，不依賴 ContentView）：偵測在跑
    /// 且 PiP 背景續跑資格齊備則不 suspend（armed 者排
    /// no-start watchdog，期限內未浮起即 failed＋force
    /// suspend，不無浮窗續跑）；資格不成立立即 suspend
    /// （真背景不適用授權對話框例外）。未偵測但 armed 且
    /// 非 suspend 專用武裝＝洩漏，清理不浮窗；suspend
    /// 專用 armed 排 no-start watchdog，系統靜默不浮也要
    /// 標 failed。
    private func handleDidEnterBackground() {
        detector.setExecutionState(.backgroundSafe)
        cancelInactiveGrace()   // 真背景不走寬限
        // 背景旗標進設定快照（v1.54）：PiP 續跑路徑不經
        // stop/refresh，GPU 深度閘門讀快照 appInBackground，
        // 不在此刷新閘門永遠讀到前景值。
        refreshSettingsSnapshot()
        if isRunning {
            if pipBackgroundContinuationEligible {
                pipBackgroundContinuationActive = true
                if pipPhase == .armed {
                    schedulePiPNoStartWatchdog()
                }
                updatePiPWarningBanner()
                return
            }
            suspendForBackground()
            return
        }
        if pipPhase == .armed {
            if pipArmedForBackgroundSuspend {
                schedulePiPNoStartWatchdog()
            } else {
                disarmPiP()   // armed 洩漏：未偵測切背景不浮窗
            }
        }
    }

    /// `force` 只供浮窗收起/失敗/no-start/關開關等「浮窗
    /// 已不存在」路徑：即使資格表面仍齊備也立即停止，
    /// 不可無浮窗背景續跑假裝。非 force 且資格齊備、
    /// 非前景時不 suspend（背景續跑延續）。
    func suspendForBackground(force: Bool = false) {
        guard isRunning else { return }
        if !force, pipBackgroundContinuationEligible,
           UIApplication.shared.applicationState != .active {
            if UIApplication.shared.applicationState == .background {
                pipBackgroundContinuationActive = true
                if pipPhase == .armed {
                    schedulePiPNoStartWatchdog()
                }
                updatePiPWarningBanner()
            }
            return
        }
        pipBackgroundContinuationActive = false
        // 先訊號、後 PiP 工作：暫停訊號不可被武裝/refresh
        // 擋在前面（背景轉換窗短，訊號送達優先）。
        // 切背景/鎖屏不可靜默停偵測（P0-10）：先發暫停訊號再停。
        // 聲音可能被背景切換截斷，震動為主要送達通道，誠實標示。
        // 已在暫停且啟用通道都已送達者不重發（第4輪C P1：
        // 舊版無條件重發，inactive→background 或已未就緒時
        // 切背景會收到第二組暫停訊號）；未送達通道繞過
        // 2 秒節流做最後一次嘗試（背景後無重試機會），
        // 通道內 0.8 秒失敗節流仍把關。stop() 的聲震停止
        // 對在播訊號延遲 teardown，不截斷（P0-1）。
        if vibrationOn, !pausedHapticDelivered {
            pausedHapticDelivered = haptics.signalPaused()
        }
        if soundOn, Date() >= mutedUntil, !pausedSoundDelivered {
            pausedSoundDelivered = sound.signalPaused()
        }
        // 暫停訊號送達紀錄快照（第5輪整合）：stop() 會清
        // latch，先存、stop 後還原到 backgroundPendingSignal，
        // 背景期間送達失敗回報更新它，回前景 start 還原
        // 補發恢復——不可因 isRunning=false 丟棄失敗回報
        // 造成 latch 假送達。
        let pendingSnapshot = (
            active: pausedSignalActive
                || pausedHapticDelivered || pausedSoundDelivered
                || !pausedUndelivered,
            undelivered: pausedUndelivered
                || (vibrationOn && !pausedHapticDelivered)
                || (soundOn && Date() >= mutedUntil
                    && !pausedSoundDelivered),
            pausedHaptic: pausedHapticDelivered,
            pausedSound: pausedSoundDelivered,
            resumeHaptic: resumeHapticDelivered,
            resumeSound: resumeSoundDelivered)
        // 訊號已發，才做 PiP 工作：已開啟但尚未武裝
        // （anchor 晚掛/武裝延後）補武裝一次；failed/
        // dismissed 不在此重試，避免背景轉換當下反覆浮起
        // 失敗/違背使用者收起。武裝成功標記 suspend 專用，
        // 與 armed 洩漏區分。
        if pipEnabled, pipPhase == .idle {
            armPiPIfEnabled()
            if pipPhase == .idle, !pipPendingRearm {
                // 已進背景才 suspend、武裝來不及：誠實標失敗，
                // 回前景看得到，不假裝浮窗有浮起；failed 即
                // teardown 多工/preview 並取消 anchor 重試。
                // disarming 排隊補武裝者不誤標 failed。
                cancelPiPAnchorRetry()
                teardownPiPBackgroundContinuation()
                pipPhase = .failed
                pipFailureReason = "切背景前浮窗未武裝完成"
            }
        }
        if pipEnabled, pipPhase == .armed || pipPhase == .active {
            pipArmedForBackgroundSuspend = true
        }
        // 偵測照停；PiP 開啟時保留武裝/浮窗顯示暫停卡片
        // （stop 內 refresh 在訊號之後），關閉時 stop 內
        // 解除武裝（本來就未武裝，行為不變）。
        stop(preservePiPForBackground: pipEnabled)
        // 橫幅定版暫停（stop 內 refreshPausedCard 之外再送
        // 明確文案）：預覽已 detach，浮窗只剩暫停宣告，
        // 不停在舊 clear 冒充背景保護。
        if pipEnabled, pipPhase == .armed || pipPhase == .active {
            pip?.updateWarning(
                text: "⚠ 偵測已暫停，沒有在保護你",
                level: .degraded)
        }
        if pipPhase == .armed {
            schedulePiPNoStartWatchdog()
        }
        backgroundPendingSignal = pendingSnapshot
        degradedReasons = ["已切出 App，偵測暫停"]
        directionBlockedReasons = ["已切出 App，偵測暫停"]
        state = WarningState(level: .notReady,
                             bannerText: "⚠ 已切出 App，偵測暫停，無法確認前方是否安全",
                             nearestArrow: "?", nearestTitle: "偵測已暫停",
                             nearestDistance: "", nearestSub: "回到 App 後請重新啟動鏡頭",
                             gateReady: false, modeLabel: "已暫停")
        updatePiPWarningBanner()
    }

    // MARK: - PiP 視訊預覽＋背景偵測浮窗（開關/武裝/事件）
    //
    // 交互不退步原則：本段不改等級/參數、不觸發熱更新
    // UI/參數切換；熱更新參數背景不套用等既有守衛不放寬，
    // PiP 浮起不代表 App 回前景，閘門不因浮窗開啟。背景
    // 續跑只延續前景已啟動且資格齊備者（開關開＋PiP 武裝/
    // 顯示＋多工相機啟用成功）；資格不成立切背景照舊
    // suspend＋暫停訊號，浮窗收起/失敗/no-start 立即
    // force suspend，絕不無浮窗背景續跑假裝。

    /// 開關切換（didSet 呼叫，值已持久化）：開啟且偵測中
    /// 立即啟用多工相機、attach preview 並武裝（不中斷
    /// 偵測）；開啟未偵測等下次 start 武裝；關閉立即解除
    /// 武裝並收起浮窗，背景續跑中關閉同步停偵測。
    /// 開啟當下 anchor chip 尚未掛上時 arm 回 anchorNotReady
    /// 保持 idle，chip 掛上後 pipAnchorHosted 補武裝。
    private func handlePiPEnabledChanged() {
        if pipEnabled {
            pipPhase = .idle
            pipFailureReason = nil
            pipPossible = nil
            pipGeneration = nil
            pipPendingRearm = false
            pipUnconfirmedActiveGeneration = nil
            pipAnchorRetryAttempts = 0
            pipAttachRetryAttempts = 0
            cancelPiPAttachRetry()
            pipArmedForBackgroundSuspend = false
            cancelPiPNoStartWatchdog()
            cancelPiPAnchorRetry()
            pipBackgroundContinuationActive = false
            if isRunning {
                if !pipMultitaskingCameraActive {
                    pipMultitaskingDeferredForNextStart = true
                }
                armPiPIfEnabled()
            }
        } else {
            forceClearPiPState()
        }
    }

    /// 強制清理 PiP 殘留（關開關/clearSettings/同值關閉）：
    /// 解除武裝收窗、phase 回 idle、失敗文案與 generation/
    /// possible/suspend 標記/排隊補武裝/watchdog 全清，
    /// 不留 armed 洩漏。disarm 非同步收尾的 retiring
    /// generation 保留供 disarmed 事件驗證（收到後只清
    /// 殘留，不重 arm——意圖已清除）。
    private func forceClearPiPState() {
        cancelPiPNoStartWatchdog()
        cancelPiPAnchorRetry()
        requestPiPDisarm()
        teardownPiPBackgroundContinuation()
        pipGeneration = nil
        pipPossible = nil
        pipPendingRearm = false
        pipUnconfirmedActiveGeneration = nil
        pipAnchorRetryAttempts = 0
        pipArmedForBackgroundSuspend = false
        pipBackgroundContinuationActive = false
        pipPhase = .idle
        pipFailureReason = nil
        // 背景續跑中被關閉/清理：浮窗已不存在，立即誠實
        // 停止，不無浮窗背景續跑（前景呼叫不觸發）。
        if isRunning,
           UIApplication.shared.applicationState == .background {
            suspendForBackground(force: true)
        }
    }

    /// 背景續跑資格與相機真值脫鉤即時撤銷：真背景且偵測
    /// 在跑、資格（即時查相機/多工/attach/possible/
    /// generation）不成立就 force suspend，不等 watchdog
    /// 週期檢查、不用快取旗標假裝續跑。前景不觸發（照舊
    /// 降級＋重啟恢復），inactive 轉換窗交 watchdog 與
    /// 授權例外把關。
    private func suspendIfBackgroundContinuationTruthLost() {
        guard isRunning,
              UIApplication.shared.applicationState == .background,
              !pipBackgroundContinuationEligible
        else { return }
        suspendForBackground(force: true)
    }

    /// 背景續跑前置（start 前呼叫為正路）：非同步啟用
    /// 多工相機，completion 回報讀回真值後成功才 attach
    /// PiP preview 並取得續跑資格；不支援/啟用失敗誠實
    /// 降級 detach，仍武裝浮窗顯示暫停卡片。
    /// 冪等：已 active 且 attach 已驗證（或啟用確認中）
    /// 直接 return，不重置 verified、不遞增 requestID
    /// 作廢在途 completion——舊版每次 arm/anchorHosted
    /// 都重跑 prepare 先撤 verified 再重驗，資格反覆
    /// 閃爍、attach 重試預算被重置、真機開 PiP 凍結。
    /// 運行中（isRunning 且非 start 前）不即時切多工
    /// 旗標：旗標未啟用者標 deferred 延至下次 start 前
    /// 套用（本輪無續跑資格）；旗標已啟用但 attach 未
    /// 驗證者只重 attach（有界退避，見 schedulePiPAttachRetry）。
    private func preparePiPBackgroundContinuation(
        allowBeforeRunning: Bool = false) {
        guard pipEnabled, isRunning || allowBeforeRunning
        else { return }
        if pipMultitaskingEnablePending { return }
        if pipMultitaskingCameraActive, pipPreviewAttachVerified,
           camera.isMultitaskingCameraAccessEnabled {
            return   // 冪等：不重置 verified
        }
        if isRunning, !allowBeforeRunning {
            if pipMultitaskingCameraActive,
               camera.isMultitaskingCameraAccessEnabled {
                attachPiPPreviewOnly()
            } else {
                // 運行中開啟：不切旗標、不停串流；延至
                // 下次 start 前套用，文案由 pipStatusText
                // 明示本輪切背景暫停（fail-closed）。
                pipMultitaskingDeferredForNextStart = true
                pipPreviewAttachVerified = false
                updatePiPWarningBanner()
            }
            return
        }
        pipMultitaskingDeferredForNextStart = false
        pipMultitaskingDisableDeferred = false
        let controller = pipController()
        pipMultitaskingRequestID += 1
        let requestID = pipMultitaskingRequestID
        pipMultitaskingEnablePending = true
        pipMultitaskingEnableFailed = false
        // 重新確認期間先撤 attach 驗證：舊驗證不可在新一輪
        // 多工/attach 確認完成前繼續支撐續跑資格。
        pipPreviewAttachVerified = false
        camera.setMultitaskingCameraAccess(enabled: true) {
            [weak self] status in
            MainActor.assumeIsolated {
                guard let self,
                      requestID == self.pipMultitaskingRequestID
                else { return }
                self.pipMultitaskingEnablePending = false
                self.pipMultitaskingCameraSupported =
                    status.supported
                self.pipMultitaskingCameraActive =
                    status.enabled && self.pipEnabled
                self.pipMultitaskingEnableFailed =
                    status.supported && !status.enabled
                if status.enabled, self.pipEnabled,
                   self.isRunning {
                    self.attachPiPPreview(requestID: requestID)
                    self.updatePiPWarningBanner()
                } else {
                    self.pipPreviewAttachVerified = false
                    if !status.enabled {
                        self.camera.detachPreviewLayer(
                            controller.previewLayer)
                    }
                    if self.isRunning,
                       UIApplication.shared.applicationState
                           == .background,
                       !self.pipBackgroundContinuationEligible {
                        self.suspendForBackground(force: true)
                    }
                }
            }
        }
    }

    /// attach PiP preview 並驗證 connection 幾何：通過才
    /// 給續跑資格；失敗旗標維持 false 並排有界退避重試，
    /// 背景續跑中驗證失敗立即 suspend。主預覽/cameraReady
    /// 不受本層結果影響（逐層遮罩，見 CameraSession）。
    private func attachPiPPreview(requestID: Int) {
        let controller = pipController()
        camera.attachPreviewLayer(controller.previewLayer) {
            [weak self] verified in
            MainActor.assumeIsolated {
                guard let self,
                      requestID == self.pipMultitaskingRequestID
                else { return }
                self.pipPreviewAttachVerified =
                    verified && self.pipEnabled && self.isRunning
                    && self.camera.isMultitaskingCameraAccessEnabled
                self.updatePiPWarningBanner()
                if self.pipPreviewAttachVerified {
                    self.pipAttachRetryAttempts = 0
                    self.cancelPiPAttachRetry()
                } else if self.isRunning,
                   UIApplication.shared.applicationState
                       == .background {
                    self.suspendForBackground(force: true)
                } else {
                    self.schedulePiPAttachRetry()
                }
            }
        }
    }

    /// 運行中 attach 重驗（多工旗標已啟用）：只重 attach，
    /// 不重切旗標。次數有界：每次嘗試計入預算，預算
    /// 耗盡或已有退避排程時不繞過（arm/anchorHosted
    /// 反覆呼叫不可灌爆 camera queue 或無限重試）。
    private func attachPiPPreviewOnly() {
        guard !pipPreviewAttachVerified,
              pipAttachRetryWork == nil,
              pipAttachRetryAttempts < 12 else { return }
        pipAttachRetryAttempts += 1
        attachPiPPreview(requestID: pipMultitaskingRequestID)
    }

    /// 背景續跑收尾：detach PiP preview（不留凍結幀）、
    /// 資格即時撤銷；supported 保留供降級文案。運行中
    /// 不即時停用多工旗標（切旗標停串流凍結）：標
    /// disableDeferred 延至停止/下次 start 前套用，期間
    /// pipEnabled/資格已撤銷、切背景照舊暫停。
    /// `applyFlagNow` 只供 stop()（camera.stop 已先排入
    /// camera queue，旗標在串流停止後才切，無凍結）與
    /// 未運行收尾。controller 未建立時不為 detach 建立。
    private func teardownPiPBackgroundContinuation(
        applyFlagNow: Bool = false) {
        cancelPiPAttachRetry()
        pipMultitaskingRequestID += 1
        let shouldDisable = pipMultitaskingCameraActive
            || pipMultitaskingEnablePending
            || camera.isMultitaskingCameraAccessEnabled
        pipMultitaskingCameraActive = false
        pipMultitaskingEnablePending = false
        pipPreviewAttachVerified = false
        pipMultitaskingDeferredForNextStart = false
        if let pip {
            camera.detachPreviewLayer(pip.previewLayer)
        }
        guard shouldDisable else {
            pipMultitaskingDisableDeferred = false
            return
        }
        if applyFlagNow || !isRunning {
            pipMultitaskingDisableDeferred = false
            camera.setMultitaskingCameraAccess(enabled: false)
        } else {
            pipMultitaskingDisableDeferred = true
        }
    }

    /// PiP 車路膠囊顯示（組合式非互斥）：label 為
    /// 完整短句、shortLabel 為放不下時的保守短句
    /// （不縮字硬塞，完整區間/側邊/降級原因留
    /// fullText 供 VO），kind 取最嚴重（onRoad=
    /// unsafe、side/降級/過期至少 degraded、精確
    /// integer 才 info 白底、永不綠）。expiresAtUptime
    /// 為單調時鐘期限（State.updatedUptime＋
    /// freshnessWindowS，同基準不進 DTO），PiP
    /// 計時器到期自行 stale。
    struct PipRoadDisplay: Equatable {
        var label: String? = nil
        var shortLabel: String? = nil
        var fullText: String? = nil
        var kind: PiPRoadLabelKind = .degraded
        var expiresAtUptime: TimeInterval? = nil
        var fresh: Bool = false
    }

    /// 組合優先序：onRoad ＞ 前方距離（kind 單一
    /// 判定：integer 單點/interval 區間/footEdge/
    /// unknown）＋側邊後綴（＋左緣/＋右緣/＋側緣，
    /// 不取代前方距離）＞ sideOnly ＞ waiting/
    /// poorGPS 無距離。方向讀 sideDirection/
    /// sideShallow，不從 statusText 猜左右；距離
    /// 讀 displayNearestM/intervalLo/Hi，不用 raw
    /// nearest 印假精確單點（kind 非 integer 永不
    /// 單點，precise 遲滯帶 uncertainty>1.5 已由
    /// kind=interval 擋下）。error/waiting 依
    /// authorizationIssue 分流短句。
    private func pipRoadLabel() -> PipRoadDisplay {
        let s = roadAheadState
        guard isRunning, roadAheadEnabled,
              s.status != "off" else {
            return PipRoadDisplay()
        }
        let ageS = ProcessInfo.processInfo.systemUptime
            - s.updatedUptime
        guard ageS
                <= RoadAhead.Parameters.freshnessWindowS
        else {
            return PipRoadDisplay(
                label: PiPRadarState.roadStaleLabel,
                shortLabel: "⚠ 車路過期·未提示≠無路",
                fullText: "前方車路：資料過期，雷達顯示"
                    + "維持 6 公尺，未提示不代表無路口",
                kind: .degraded)
        }
        let expires = s.updatedUptime
            + RoadAhead.Parameters.freshnessWindowS
        func done(_ label: String?,
                  _ kind: PiPRoadLabelKind,
                  short: String? = nil)
            -> PipRoadDisplay {
            // Q5：PiP label 消費 roadPill 同組 reason
            // （incompleteRelevant 附加不互斥；
            // incompleteFar 不進 label）。有標籤才
            // 附加，無標籤（精確無路）不因 far 噪音；
            // relevant 時精確無路亦須明示不完整。
            var label = label
            var short = short ?? label
            var kind = kind
            if s.incompleteRelevant {
                if label == nil {
                    label = "車路地圖不完整·未提示≠無路"
                    short = "車路不完整"
                } else if !(label?.contains("不完整")
                            ?? false) {
                    label = (label ?? "") + "·地圖不完整"
                    short = (short ?? "") + "·不完整"
                }
                if kind == .info { kind = .degraded }
            }
            return PipRoadDisplay(
                label: label, shortLabel: short,
                fullText: label == nil ? nil : s.statusText,
                kind: kind, expiresAtUptime: expires,
                fresh: true)
        }
        // 授權問題優先分流（waiting/error 皆然）：
        // 不被「查詢失敗/定位中」吞掉設定引導。
        switch s.authorizationIssue {
        case "denied":
            return done("車路定位未授權·去設定",
                        .degraded, short: "車路未授權")
        case "restricted":
            return done("車路定位受限·去設定",
                        .degraded, short: "車路受限")
        case "reducedAccuracy":
            return done("精確定位關閉·去設定",
                        .degraded, short: "精確定位關")
        case "notDetermined":
            return done("車路等待·定位授權",
                        .degraded, short: "車路待授權")
        default:
            break
        }
        if s.onRoad || s.status == "onRoad"
            || s.distanceKind == "onRoad" {
            let reference = !s.precise
                || (s.accuracyM ?? .infinity) > 3
            return done(
                "⚠ 可能在車道上"
                    + (reference ? "·僅供參考" : "·看車"),
                .unsafe, short: "⚠ 在車道上")
        }
        // 側邊後綴（前方距離存在時附加，不互斥）。
        let sideSuffix: String = {
            guard let dir = s.sideDirection else { return "" }
            let edge = dir == "left" ? "左緣"
                : dir == "right" ? "右緣" : "側緣"
            return "＋" + edge + (s.sideShallow ? "?" : "")
        }()
        let sideDegraded = s.sideDirection != nil
        let hysteresis = s.precise
            && ((s.accuracyM ?? 0)
                    > RoadAhead.Parameters
                        .gpsExtendMaxAccuracyM
                || (s.headingAccuracyDeg ?? .infinity)
                    > RoadAhead.Parameters
                        .headingExtendMaxAccuracyDeg)
        func hiText(_ hi: Double) -> String {
            hi == hi.rounded()
                ? "\(Int(hi))" : String(format: "%.1f", hi)
        }
        // 前方距離（ok/poorGPS 皆走 kind，poorGPS
        // 不再只說定位誤差大丟區間）。
        switch s.distanceKind {
        case "integer":
            if let shown = s.displayNearestM,
               shown.isFinite, shown >= 0,
               (s.uncertaintyM ?? .infinity) <= 1.5 {
                let kind: PiPRoadLabelKind =
                    hysteresis || sideDegraded
                    ? .degraded : .info
                return done(
                    "入路約\(Int(shown.rounded()))m·留意"
                        + sideSuffix,
                    kind,
                    short: "入路約\(Int(shown.rounded()))m")
            }
        case "interval":
            if let lo = s.intervalLoM,
               let hi = s.intervalHiM,
               lo.isFinite, hi.isFinite, hi >= lo {
                let label = lo <= 0
                    ? "入路可能腳邊–\(hiText(hi))m·誤差"
                    : "入路\(Int(lo))–\(hiText(hi))m·誤差"
                let short = lo <= 0
                    ? "入路可能腳邊·誤差"
                    : "入路可能近至\(Int(lo))m·誤差"
                return done(label + sideSuffix,
                            .degraded, short: short)
            }
        case "footEdge":
            return done("車路邊在腳邊·留意",
                        .degraded, short: "車路在腳邊")
        case "unknown":
            return done("附近可能有車路·無法定距"
                            + sideSuffix,
                        .degraded, short: "附近可能有車路")
        default:
            break
        }
        if s.distanceKind == "sideOnly"
            || s.sideRoad || s.status == "sideRoad" {
            let dir = s.sideDirection
            let side = dir == "left" ? "左側"
                : dir == "right" ? "右側" : "側前方"
            let maybe = s.sideShallow || !s.precise
            return done(
                side + (maybe ? "可能有車路·留意"
                              : "車路邊緣·留意"),
                .degraded, short: side + "有車路")
        }
        switch s.status {
        case "waiting":
            if s.statusText.contains("地圖資料不完整") {
                return done("車路資料不完整·未提示≠無路",
                            .degraded, short: "車路不完整")
            }
            let retry = s.retryInS.flatMap {
                $0 > 0 ? min($0, 300) : nil
            }
            switch s.waitingReason {
            case "locating":
                return done("車路等待·定位中", .degraded)
            case "querying":
                return done(retry.map {
                    "車路等待·約\($0)s後重查"
                } ?? "車路等待·地圖查詢中", .degraded,
                    short: "車路等待中")
            case "backoff":
                return done(retry.map {
                    "車路等待·退避約\($0)s"
                } ?? "車路等待·退避中", .degraded,
                    short: "車路退避中")
            case "poorAccuracy":
                return done("車路等待·定位精度不足",
                            .degraded, short: "定位精度不足")
            case "loadShed":
                return done(retry.map {
                    "車路等待·降載約\($0)s後重查"
                } ?? "車路等待·降載暫停", .degraded,
                    short: "車路降載中")
            default:
                return done("車路等待·未提示≠無路",
                            .degraded, short: "車路等待中")
            }
        case "poorGPS":
            return done("車路定位差·未提示≠無路",
                        .degraded, short: "車路定位差")
        case "headingUnknown":
            return done("車路朝向不明·未提示≠無路",
                        .degraded, short: "車路朝向不明")
        case "error":
            return done("車路查詢失敗·未提示≠無路",
                        .degraded, short: "車路查詢失敗")
        case "ok":
            // hold 延伸 10m 但當下無距離：同主膠囊
            // 明示未提示不代表無路口，不沉默像沒路。
            return done(s.displayRangeM > 6
                        ? "未提示≠無路口" : nil,
                        hysteresis ? .degraded : .info)
        case "noRoad":
            // 精確無路不顯示避噪音；遲滯帶/降級明示
            // 不假精確。到期後 PiP 計時器改過期句
            // （expiresAtUptime 照給）。
            return done(hysteresis || !s.precise
                        ? "車路定位誤差·未提示≠無路" : nil,
                        .degraded, short: "車路定位誤差")
        default:
            return done("車路狀態不明·未提示≠無路",
                        .degraded, short: "車路狀態不明")
        }
    }

    /// PiP 警告橫幅同步（publish/降級/進背景/浮起時呼叫）：
    /// 等級映射到 PiPWarningLevel（notReady/degraded 皆灰
    /// 底降級，不假綠），文案帶橫幅＋降級理由；結果過期
    /// （state 年齡 >0.7 秒或 gate 未就緒）明示過期/未就緒，
    /// 不停在舊 clear。未武裝/未顯示不送（arm 後由
    /// applyPiPArmResult 補送當下狀態）。
    private func updatePiPWarningBanner() {
        guard pipEnabled, let pip,
              pipPhase == .armed || pipPhase == .active
        else { return }
        // 走廊覆蓋閘門（藍帶宣稱，Q5 單一真相）：
        // coverageReadyNow = publish CoverageAssessment
        // 完整覆蓋（幾何 1.2–6m 全平面 ±0.6m＋深度
        // 分帶無結構性破洞）＋新鮮＋degraded 空。
        // 主介面/DTO/JS 同 predicate，不在此重算
        // 幾何（舊版 PiP 只驗 3/6m ±0.3m、publish
        // 只驗 1.2m，低高度假藍/假綠來源）。
        // PiPController（Q7）消費 PiPRadarState
        // .coverageReady 欄位畫實心藍帶；false 時
        // visible-unconfirmed 斜紋由顯示層處理。
        // caution/danger 障礙存在不擋藍帶（覆蓋
        // 完整仍可藍，障礙標記中斷呈現）。
        let pipGeo = geometrySnapshot()
        let pipTiltDeg = tiltDeg, pipRollDeg = rollDeg
        let coverageReady = coverageReadyNow
        // 可見地面多邊形（同 WebBridge bev.visiblePolygon
        // 逐列 0.2m 保守內縮、封頂 6m）：PiP 藍帶與距離圈
        // 裁到此環內，不以矩形藍帶假覆蓋近盲區/roll 側邊
        // 未覆蓋區。閘門關/未運行/列數不足回空，PiP 不宣稱
        // 覆蓋（coverageReady 亦已擋藍帶，雙重 fail-closed）。
        let pipVisiblePolygon: [[Double]] = {
            guard isRunning, state.gateReady else { return [] }
            var left: [[Double]] = []
            var right: [[Double]] = []
            var d = 0.2
            while d <= 6.0 + 0.001 {
                let dist = min(d, 6.0)
                guard let range = pipGeo.visibleLatRangeM(
                    atForwardM: dist, tiltDeg: pipTiltDeg,
                    rollDeg: pipRollDeg) else {
                    if left.isEmpty { d += 0.2; continue }
                    break
                }
                let inset = max(0.05,
                                (range.right - range.left) * 0.03)
                guard range.right - range.left > inset * 2 else {
                    if left.isEmpty { d += 0.2; continue }
                    break
                }
                left.append([range.left + inset, dist])
                right.append([range.right - inset, dist])
                d += 0.2
            }
            guard left.count >= 2 else { return [] }
            let ring = left + right.reversed()
            guard ring.allSatisfy({
                $0[0].isFinite && abs($0[0]) <= 20
                    && $0[1] >= 0 && $0[1] <= 6.0
            }) else { return [] }
            return ring
        }()
        // PiP 雷達圖與橫幅同源同幀；過期/未運行 stale 灰化。
        // updatedAtUptime 以 stateAge 回推單調狀態時刻，
        // 雷達自身 1.2 秒時效由 PiP 端把關，不被橫幅
        // 更新洗白。車路文案/路段/range 同一新鮮度閘
        // （pipRoadLabel 組合式）：過期清段縮回 6m 且
        // 文案改過期句，不默默消失像無路；
        // expiresAtUptime 供 PiP 計時器在引擎無新幀
        // 時自行 stale 同步。
        let pipRoad = pipRoadLabel()
        // consumer drop 診斷（第29項）：PiP 新鮮度閘
        // 清段/縮回 6m 計數＋轉換 log，恢復亦記。
        // 只在 drop key 轉換時計（逐幀同 stale 不
        // 灌水，noteMapDrop 每呼叫累計）。
        let pipDropKey: String? = pipRoad.fresh ? nil
            : roadAheadEnabled
                && roadAheadState.status != "off"
                && (!roadAheadState.segments.isEmpty
                    || roadAheadState.displayRangeM > 6)
            ? (isRunning ? "stale" : "notRunning") : nil
        if pipDropKey != lastPipRoadDropKey {
            lastPipRoadDropKey = pipDropKey
            if let pipDropKey {
                WebDiagnostics.shared.noteMapDrop(
                    consumer: "pip", reason: pipDropKey)
            } else if pipRoad.fresh {
                WebDiagnostics.shared.noteMapConsumerOK(
                    consumer: "pip")
            }
        }
        pip.updateRadar(PiPRadarState(
            obstacles: obstacles.map { o in
                PiPRadarObstacle(
                    distM: o.dist, latM: o.lat, bearingDeg: o.bearing,
                    widthM: o.widthM, heightM: o.heightM,
                    safetyHalfWidthM: o.halfWidth,
                    widthTruncated: o.widthTruncated,
                    superClassRaw: o.superClass.rawValue,
                    level: o.level == .danger ? .danger
                        : o.level == .caution ? .caution
                        : o.level == .clear ? .clear : .degraded,
                    tooClose: o.tooClose,
                    isTarget: o.id == nearestId)
            },
            isRunning: isRunning,
            gateReady: state.gateReady && isRunning && stateAgeMs <= 700,
            coverageReady: coverageReady,
            blindZoneM: blindZoneM.isFinite ? blindZoneM : 6,
            visiblePolygon: pipVisiblePolygon,
            tiltDeg: motionReady ? tiltDeg : nil,
            stale: !isRunning || stateAgeMs > 700,
            // 單調時鐘狀態時刻（systemUptime 基準，
            // 與 road 錨點同基準）：以 stateAge 回推，
            // 牆鐘跳動不續命/不誤殺。
            updatedAtUptime:
                ProcessInfo.processInfo.systemUptime
                - Double(max(stateAgeMs, 0)) / 1000,
            leftWallM: sideWalls.left.hasWall
                ? sideWalls.left.distanceM : nil,
            rightWallM: sideWalls.right.hasWall
                ? sideWalls.right.distanceM : nil,
            sideWallAttitudeStatus: sideWalls.attitudeStatus,
            roadRangeM: pipRoad.fresh
                ? roadAheadState.displayRangeM : 6.0,
            // 先去重再封頂（與 DTO 共用 helper）：
            // 舊 prefix(24) 先截斷，重複段吃額度。
            roadSegments: RoadSegmentPolygons.convert(
                pipRoad.fresh ? roadAheadState.segments : [])
                .polygons,
            roadLabel: pipRoad.label,
            roadLabelShort: pipRoad.shortLabel,
            roadFullText: pipRoad.fullText,
            roadLabelKind: pipRoad.kind,
            roadExpiresAtUptime: pipRoad.expiresAtUptime))
        let level: PiPController.WarningLevel
        switch state.level {
        case .danger: level = .danger
        case .caution: level = .caution
        case .clear: level = .clear
        case .degraded, .notReady: level = .degraded
        }
        let visibleBanner = HiddenDegradedDisplay
            .visibleText(state.bannerText)
        var text = visibleBanner.isEmpty
            ? "⚠ 無法確認前方是否安全" : visibleBanner
        if state.level >= .caution {
            // 警告橫幅本身不含降級清單，浮窗小窗須一併
            // 揭露；定案不顯示五項 joined 前濾，濾後
            // 空則不加括號（等級/閘門讀未濾本體不變）。
            let visibleDegraded = HiddenDegradedDisplay
                .visibleTexts(degradedReasons)
            if !visibleDegraded.isEmpty {
                text += "（降級："
                    + visibleDegraded.joined(separator: "、")
                    + "）"
            }
        }
        if !isRunning {
            // 偵測已停/暫停：舊 clear/caution/danger 一律
            // 降級送出，不停在舊等級冒充保護中；state 本身
            // 已是 notReady/degraded 時保留其誠實文案。
            if state.level >= .clear {
                text = "⚠ 偵測已暫停，沒有在保護你"
            }
            pip.updateWarning(text: text, level: .degraded)
            return
        }
        if stateAgeMs > 700 {
            // 過期不只換文案：等級一併降 degraded，舊
            // clear 綠底/caution/danger 顏色不可殘留。
            text = "⚠ 結果已過期（\(stateAgeMs / 1000) 秒前），無法確認前方是否安全"
            pip.updateWarning(text: text, level: .degraded)
            return
        }
        if !pipPreviewAttachLiveVerified {
            // PiP 層無視覺遮罩：attach 未驗證（快取或即時
            // 逐層鏡像任一不成立）時浮窗預覽不可信，強制
            // degraded 灰底，不送 clear 綠橫幅（caution/
            // danger 亦降灰並明示未驗證，不以未驗證預覽
            // 背書任何等級）。
            text = "⚠ PiP 預覽未驗證，無法確認前方是否安全"
            pip.updateWarning(text: text, level: .degraded)
            return
        }
        if !state.gateReady, state.level == .clear {
            // gate 未就緒的 clear 不可送綠（理論上不應發生，
            // fail-closed 改送降級文案）。
            text = "⚠ 偵測未就緒，無法確認前方是否安全"
            pip.updateWarning(text: text, level: .degraded)
            return
        }
        pip.updateWarning(text: text, level: level)
    }

    /// 向 controller 解除武裝並登記 retiring generation，
    /// 使非同步 stopped/failed/disarmed 事件能通過驗證
    /// （舊於 retiring 者丟棄）。released 的 disarmed 亦
    /// 非同步送達，同樣登記；notArmed 且無排隊意圖時清
    /// retiring（無事件可等），有排隊意圖時保留等 disarmed。
    @discardableResult
    private func requestPiPDisarm() -> PiPController.DisarmResult? {
        guard let pip else {
            pipRetiringGeneration = nil
            return nil
        }
        let result = pip.disarm()
        switch result {
        case .released:
            pipRetiringGeneration = pipGeneration
        case .stopping(let generation):
            pipRetiringGeneration = generation
        case .notArmed:
            if !pipPendingRearm { pipRetiringGeneration = nil }
        }
        return result
    }

    /// 武裝浮窗（開關開 + 偵測中 + 不在背景才武裝；inactive
    /// 轉換窗允許補武裝，偵測啟動本身仍受 start 前景把關）。
    /// prepare 冪等/運行中延後切旗標（見該函式），arm 不
    /// 重置 attach 重試預算。failed/dismissed 降級保留期
    /// 不重試（下次 start/切換開關才重試）。
    private func armPiPIfEnabled() {
        guard pipEnabled, isRunning,
              pipPhase != .failed, pipPhase != .dismissed,
              UIApplication.shared.applicationState != .background
        else { return }
        pipAnchorRetryAttempts = 0
        preparePiPBackgroundContinuation()
        applyPiPArmResult(pipController().arm())
    }

    /// arm()/anchorHosted() 結果結算（實際 API 見
    /// PiPController.swift，六種結果全處理）：
    /// - armed/alreadyArmed：武裝完成（armed 只代表
    ///   controller 已建立，不保證浮起，possibleChanged
    ///   與 watchdog 負責誠實降級）。新 generation 重置
    ///   possible 待 KVO 初值，不沿用上一輪判定。
    /// - alreadyActive：浮起/收起進行中，不直接標 active
    ///   取得資格——收起進行中亦回此值。已是 active（經
    ///   started 確認）才保留；其餘標 armed＋未確認
    ///   generation，started/willStart 確認前資格不成立，
    ///   並排 no-start watchdog 期限後判 failed。
    /// - anchorNotReady：anchor 未掛上，保持 idle 不標
    ///   failed；先前 armed 者 controller 已拆除舊組，
    ///   phase 同步回 idle。除 pipAnchorHosted 外另有限
    ///   次自動重試（anchor 晚掛/版面未定不靠事件）。
    /// - disarming：上一輪非同步 stop 未完成，排隊補
    ///   武裝意圖，收到 disarmed 後才重 arm；phase 一律
    ///   回 idle 撤銷續跑資格，收起中不假裝浮窗還在。
    /// - unsupported：誠實標 failed，不假裝已開啟可用。
    private func applyPiPArmResult(_ result: PiPController.ArmResult) {
        switch result {
        case .armed(let generation):
            cancelPiPAnchorRetry()
            pipAnchorRetryAttempts = 0
            pipGeneration = generation
            pipRetiringGeneration = nil
            pipPendingRearm = false
            pipUnconfirmedActiveGeneration = nil
            pipPossible = nil
            pipPhase = .armed
            pipFailureReason = nil
            if isRunning { pipArmedForBackgroundSuspend = false }
            updatePiPWarningBanner()   // arm 後橫幅重置，補送當下狀態
        case .alreadyArmed(let generation):
            cancelPiPAnchorRetry()
            pipAnchorRetryAttempts = 0
            if generation != pipGeneration { pipPossible = nil }
            pipGeneration = generation
            pipRetiringGeneration = nil
            pipPendingRearm = false
            pipUnconfirmedActiveGeneration = nil
            pipPhase = .armed
            pipFailureReason = nil
            if isRunning { pipArmedForBackgroundSuspend = false }
            updatePiPWarningBanner()
        case .alreadyActive(let generation):
            cancelPiPAnchorRetry()
            pipAnchorRetryAttempts = 0
            pipGeneration = generation
            pipRetiringGeneration = nil
            pipPendingRearm = false
            if pipPhase == .active {
                // 已經 started 確認的 active 才保留資格；
                // 不重排 watchdog、不洗掉確認狀態。
                pipFailureReason = nil
                pipUnconfirmedActiveGeneration = nil
            } else if pipPhase == .failed
                        || pipPhase == .dismissed {
                // 降級保留期不被 alreadyActive 洗掉，資格
                // 維持不成立，等 stopped/disarmed 結算。
                pipUnconfirmedActiveGeneration = generation
            } else {
                // 未確認：標 armed 等 started，不標 active；
                // 資格由未確認 generation 擋下，期限內無
                // started 由 no-start watchdog 判 failed。
                pipFailureReason = nil
                pipPhase = .armed
                pipUnconfirmedActiveGeneration = generation
                schedulePiPNoStartWatchdog()
            }
            updatePiPWarningBanner()
        case .anchorNotReady:
            cancelPiPNoStartWatchdog()
            pipGeneration = nil
            pipPossible = nil
            pipPendingRearm = false
            pipUnconfirmedActiveGeneration = nil
            pipArmedForBackgroundSuspend = false
            pipPhase = .idle
            pipFailureReason = nil
            schedulePiPAnchorRetry()
        case .disarming(let generation):
            cancelPiPNoStartWatchdog()
            cancelPiPAnchorRetry()
            pipRetiringGeneration = generation
            pipGeneration = nil
            pipPossible = nil
            pipPendingRearm = true
            pipUnconfirmedActiveGeneration = nil
            pipArmedForBackgroundSuspend = false
            pipFailureReason = nil
            pipPhase = .idle   // 收起中即撤資格，不保留 active
        case .unsupported:
            cancelPiPNoStartWatchdog()
            cancelPiPAnchorRetry()
            teardownPiPBackgroundContinuation()
            pipGeneration = nil
            pipPossible = false
            pipPendingRearm = false
            pipUnconfirmedActiveGeneration = nil
            pipArmedForBackgroundSuspend = false
            pipPhase = .failed
            pipFailureReason = "此裝置不支援 PiP"
        }
    }

    /// 解除武裝並收窗，armed/active phase 回 idle；
    /// failed/dismissed 降級文案保留（回前景不洗掉），
    /// generation 清除使遲到事件只剩 retiring 號可驗證。
    /// clearPendingRearm=false 只供 stopped 結算：舊窗
    /// 收起完成中、排隊補武裝意圖保留等 disarmed 重 arm。
    private func disarmPiP(clearPendingRearm: Bool = true) {
        cancelPiPNoStartWatchdog()
        cancelPiPAnchorRetry()
        requestPiPDisarm()
        pipGeneration = nil
        pipPossible = nil
        pipUnconfirmedActiveGeneration = nil
        if clearPendingRearm { pipPendingRearm = false }
        pipArmedForBackgroundSuspend = false
        if pipPhase == .armed || pipPhase == .active {
            pipPhase = .idle
        }
    }

    private func cancelPiPNoStartWatchdog() {
        pipNoStartWork?.cancel()
        pipNoStartWork = nil
    }

    private func cancelPiPAnchorRetry() {
        pipAnchorRetryWork?.cancel()
        pipAnchorRetryWork = nil
    }

    private func cancelPiPAttachRetry() {
        pipAttachRetryWork?.cancel()
        pipAttachRetryWork = nil
    }

    /// attach 驗證失敗有界退避重驗：延遲 0.5→1→2→4 秒
    /// （上限）只重 attach 不重切多工旗標；開關關/停
    /// 偵測/進背景/已驗證即停，嘗試總數上限 12（計入
    /// 點在 attachPiPPreviewOnly），耗盡維持無資格誠實
    /// 降級，下次 start/切換開關才重置預算。
    private func schedulePiPAttachRetry() {
        cancelPiPAttachRetry()
        guard pipEnabled, isRunning, !pipPreviewAttachVerified,
              pipMultitaskingCameraActive,
              pipAttachRetryAttempts < 12,
              UIApplication.shared.applicationState != .background
        else { return }
        let delay = min(4.0, 0.5 * pow(2.0,
            Double(min(pipAttachRetryAttempts, 3))))
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pipEnabled, self.isRunning,
                      !self.pipPreviewAttachVerified,
                      UIApplication.shared.applicationState
                          != .background
                else { return }
                self.pipAttachRetryWork = nil
                self.preparePiPBackgroundContinuation()
            }
        }
        pipAttachRetryWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work)
    }

    /// anchorNotReady 有限重試：0.5 秒間隔、最多 12 次
    /// （約 6 秒）以 anchorHosted 重驗（未武裝等同 arm、
    /// 已武裝重驗 anchor）；不重跑多工 prepare，避免
    /// attach 驗證反覆撤銷。開關關/停偵測/進背景/
    /// phase 已非 idle 即停；上限後停在 idle 誠實降級，
    /// pipAnchorHosted/手動 arm 重置次數再試。
    private func schedulePiPAnchorRetry() {
        cancelPiPAnchorRetry()
        guard pipEnabled, isRunning, pipPhase == .idle,
              pipAnchorRetryAttempts < 12,
              UIApplication.shared.applicationState != .background
        else { return }
        pipAnchorRetryAttempts += 1
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pipEnabled, self.isRunning,
                      self.pipPhase == .idle,
                      self.pipPhase != .failed,
                      self.pipPhase != .dismissed,
                      UIApplication.shared.applicationState
                          != .background
                else { return }
                self.pipAnchorRetryWork = nil
                self.applyPiPArmResult(
                    self.pipController().anchorHosted())
            }
        }
        pipAnchorRetryWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.5, execute: work)
    }

    /// silent no-start watchdog：進背景/suspend 後期限內
    /// 無 started 事件（系統靜默不浮）標 failed 保留文案；
    /// willStart 到達時以較短期限重排（等 started 跟上）。
    /// 回前景已收窗（phase 非 armed）或 generation 已換
    /// 時不作用；failed 標記後回前景不洗掉。possibleChanged
    /// (false) 本身不判 failed（初值可能先 false 後 true），
    /// 背景期限屆滿仍未浮起才在此誠實降級。
    private func schedulePiPNoStartWatchdog(delay: TimeInterval = 3) {
        cancelPiPNoStartWatchdog()
        guard pipEnabled, pipPhase == .armed,
              let generation = pipGeneration else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pipEnabled,
                      self.pipPhase == .armed,
                      self.pipGeneration == generation,
                      // 一般 armed 只在真背景判定 no-start：
                      // inactive（來電/控制中心）PiP 本來就
                      // 不浮，不可誤標 failed，進背景時重排。
                      // alreadyActive 未確認者例外：controller
                      // 已宣稱浮起/收起進行中，期限內無
                      // started/stopped 結算即誠實判 failed，
                      // 不分前景背景、不無限期假 armed。
                      UIApplication.shared.applicationState
                          == .background
                        || self.pipUnconfirmedActiveGeneration
                            == generation
                else { return }
                self.pipPhase = .failed
                self.pipFailureReason = "切背景後浮窗未浮起（系統未啟動 PiP）"
                self.pipPossible = false
                self.pipPendingRearm = false
                self.pipUnconfirmedActiveGeneration = nil
                self.requestPiPDisarm()
                self.teardownPiPBackgroundContinuation()
                self.pipGeneration = nil
                self.pipArmedForBackgroundSuspend = false
                self.pipNoStartWork = nil
                // 背景續跑中浮窗未浮起＝無浮窗續跑，立即
                // force suspend 誠實停止（暫停卡片路徑
                // isRunning=false、前景未確認逾期皆不誤停
                // 前景偵測）。
                if self.isRunning,
                   UIApplication.shared.applicationState
                       == .background {
                    self.suspendForBackground(force: true)
                }
            }
        }
        pipNoStartWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work)
    }

    /// anchor chip 已掛上畫面（ContentView onAppear）：
    /// 不分 phase 呼叫 controller.anchorHosted()——idle
    /// 補武裝、armed 重驗 anchor（被移除回 anchorNotReady
    /// 回 idle、換 window 重建新 generation）、active 回
    /// alreadyActive 不覆蓋、disarming 排隊補武裝。
    /// 引擎把關：開關關閉、failed/dismissed 降級保留期
    /// 不呼叫（不洗文案、不違背使用者收起）；未偵測不
    /// 武裝（不製造 armed 洩漏）、背景不重建 controller。
    /// 延到下一輪主執行緒，不在 SwiftUI view update
    /// 期間改 @Published。
    func pipAnchorHosted() {
        Task { @MainActor [weak self] in
            guard let self, self.pipEnabled, self.isRunning,
                  self.pipPhase != .failed,
                  self.pipPhase != .dismissed,
                  UIApplication.shared.applicationState != .background
            else { return }
            // anchor 掛上只重驗/補武裝浮窗：不重跑 prepare
            // （不重置 verified、不切多工旗標）、不重置
            // attach 重試預算——chip 反覆掛載不可把有界
            // 退避洗成無限重試或讓資格反覆閃爍。
            self.pipAnchorRetryAttempts = 0
            self.applyPiPArmResult(
                self.pipController().anchorHosted())
        }
    }

    /// 回前景（willEnterForeground / didBecomeActive 兩路徑，
    /// init 觀察者驅動，不依賴 ContentView 掛載；scenePhase
    /// 重複呼叫冪等）：
    /// - 背景續跑中回前景：收起浮窗並排隊重武裝（下次切
    ///   背景再浮起），偵測保持運行不重啟、不清狀態。
    /// - 偵測在跑但未續跑（授權對話框等短暫 inactive 未被
    ///   suspend）：不解除武裝，phase idle 者補武裝。
    /// - 未偵測：收窗/解除武裝，偵測維持暫停不自動恢復；
    ///   failed/dismissed 文案保留給使用者看，不在此洗掉。
    func handleReturnToForeground() {
        // 背景旗標清除（v1.54）：willEnterForeground 當下
        // applicationState=inactive（非 background），快照
        // 旗標即清，GPU 深度閘門開啟、第一幀自動恢復排
        // 深度，不需使用者操作。背景期間在途 GPU 深度若
        // 失敗寫了退避（nextDepthAttemptAt 最長 4 秒），
        // 一併歸零到期/失敗計數，回前景不被背景退避拖住；
        // ANE 後端背景照常運作，不動其退避。
        refreshSettingsSnapshot()
        if depthBackendUsesGPU() {
            depthLock.lock()
            nextDepthAttemptAt = 0
            depthFailures = 0
            depthLock.unlock()
        }
        // 只在真正 active 才取消寬限；willEnterForeground
        // 當下仍 inactive，取消了又卡 inactive 會無到期停。
        if UIApplication.shared.applicationState == .active {
            // v1.54：只有真正 active（didBecomeActive）才
            // 切回 GPU 前景槽；willEnterForeground 仍
            // inactive，不可提早提交 GPU。
            detector.setExecutionState(.foreground)
            cancelInactiveGrace()
            // Q6 回前景：deferred retry 掃 retained
            // staging（偵測中 ModelStore 內部不搶）。
            configureModelDeferredRetry()
            noteModelServingState()
        }
        if isRunning {
            if pipBackgroundContinuationActive
                || pipPhase == .active {
                // 收窗：disarm 非同步收尾，排隊意圖保留，
                // disarmed 或 didBecomeActive 時重武裝；
                // 多工相機/preview 不 teardown，偵測續跑。
                pipBackgroundContinuationActive = false
                cancelPiPNoStartWatchdog()
                pipArmedForBackgroundSuspend = false
                disarmPiP(clearPendingRearm: false)
                if pipEnabled {
                    pipPendingRearm = true
                    if UIApplication.shared.applicationState
                        == .active {
                        armPiPIfEnabled()
                    }
                }
                return
            }
            if pipEnabled, pipPhase == .idle,
               UIApplication.shared.applicationState == .active {
                armPiPIfEnabled()
            }
            return
        }
        cancelPiPNoStartWatchdog()
        pipBackgroundContinuationActive = false
        pipArmedForBackgroundSuspend = false
        disarmPiP()
        // 背景 suspend 期間保留的延後授權，回前景且
        // 未偵測才跳框（willEnterForeground 尚 inactive
        // 時 helper 不兌現，didBecomeActive 再呼叫）。
        redeemAuthorizationIfIdle()
    }

    /// PiP 事件（主執行緒，PiPController 經 serial queue
    /// 保序轉送；struct 帶 generation + kind，見
    /// PiPControllerEvent）。generation 驗證：只接受現行
    /// 武裝或 retiring（disarm 收尾中）號，舊 generation
    /// 事件一律丟棄——不殺新武裝、不偽造 active/failed/
    /// dismissed、不觸發補武裝。先驗 generation、再做
    /// fail-closed 判定：舊 generation 事件不觸發 suspend
    /// 也不結算新武裝；驗證通過後各分支依當下資格判定
    /// （possibleChanged/started 先更新確認狀態再判，
    /// 不被事件本身要解除的未確認狀態誤殺），非前景且
    /// 偵測在跑、資格不成立（授權未決定期間 inactive
    /// 除外）立即 suspend，收窗/失敗/disarmed 即停，
    /// 不無浮窗續跑。
    private func handlePiPEvent(_ event: PiPController.Event) {
        let isCurrent = event.generation == pipGeneration
        let isRetiring = event.generation == pipRetiringGeneration
        guard isCurrent || isRetiring else { return }
        // retiring 舊輪事件而新一輪已武裝：只清 retiring
        // 登記（disarmed），不結算/不殺新武裝、不 teardown
        // 新一輪多工與 preview。
        if isRetiring, !isCurrent, pipGeneration != nil {
            if case .disarmed = event.kind {
                pipRetiringGeneration = nil
            }
            return
        }
        let appState = UIApplication.shared.applicationState
        let authPendingInactive = appState == .inactive
            && AVCaptureDevice.authorizationStatus(for: .video)
                == .notDetermined
        // 本事件發生時是否背景續跑中（phase 變更前快照）：
        // 收起/失敗據此立即停偵測，不無浮窗續跑。只認續跑
        // 旗標：回前景收窗已先清旗標並排隊重武裝，其
        // stopped/disarmed 即使 appState 尚在轉換中也不得
        // 誤殺保持運行的偵測。旗標於進背景/willStart/
        // started 設定，浮窗可被收起前必已設定。
        let wasContinuing = pipBackgroundContinuationActive
        switch event.kind {
        case .willStart:
            if isRetiring, !isCurrent {
                // 舊窗竟要浮起而無現行武裝：非前景偵測在跑
                // 且資格不成立立即 suspend，不標 active。
                if isRunning, !pipBackgroundContinuationEligible,
                   appState != .active, !authPendingInactive {
                    suspendForBackground()
                }
                return
            }
            // willStart 是浮起進行中的確認：解除 alreadyActive
            // 未確認狀態、possible 視為成立，再判資格。
            pipUnconfirmedActiveGeneration = nil
            pipPossible = true
            if pipBackgroundContinuationEligible {
                // 資格齊備浮起中：不 suspend，偵測續跑；
                // armed 者以較短期限等 started，未浮起由
                // watchdog failed＋force suspend。
                if UIApplication.shared.applicationState
                    == .background {
                    pipBackgroundContinuationActive = true
                }
                if pipPhase == .armed {
                    schedulePiPNoStartWatchdog(delay: 2)
                }
                updatePiPWarningBanner()
                return
            }
            // 資格不成立：浮窗即將浮起、暫停卡片宣告偵測
            // 已暫停，偵測還在跑就立即 suspend 使宣告為真
            // （不等 started、不等切背景通知；suspend 保留
            // 武裝並排 watchdog，下方以較短期限重排）。
            if isRunning { suspendForBackground() }
            // armed 洩漏（未偵測、非 suspend 專用）竟要浮起：
            // 立即解除，未偵測切背景不浮窗；failed/dismissed
            // 文案由 disarmPiP 保留。
            if !isRunning, !pipArmedForBackgroundSuspend {
                disarmPiP()
                return
            }
            if pipPhase == .armed {
                schedulePiPNoStartWatchdog(delay: 2)
            }
        case .started:
            if isRetiring, !isCurrent {
                // 舊窗竟浮起而無現行武裝：非前景偵測在跑且
                // 資格不成立立即 suspend，不標 active。
                if isRunning, !pipBackgroundContinuationEligible,
                   appState != .active, !authPendingInactive {
                    suspendForBackground()
                }
                return
            }
            // started 是浮起完成的確認：解除未確認狀態、
            // possible 視為成立，再判其餘資格（attach/
            // 多工/相機真值不成立仍 suspend 顯示暫停卡片）。
            pipUnconfirmedActiveGeneration = nil
            pipPossible = true
            guard pipPhase == .armed || pipPhase == .active else {
                if isRunning,
                   !pipBackgroundContinuationEligible,
                   appState != .active, !authPendingInactive {
                    suspendForBackground()
                }
                return
            }
            if pipBackgroundContinuationEligible {
                // 背景續跑浮起完成：偵測不中斷，橫幅同步
                // 當下等級/文案（過期/降級由 helper 誠實）。
                cancelPiPNoStartWatchdog()
                pipPhase = .active
                pipFailureReason = nil
                pipPossible = true
                if UIApplication.shared.applicationState
                    != .active {
                    pipBackgroundContinuationActive = true
                }
                updatePiPWarningBanner()
                return
            }
            // 資格不成立而窗已浮起、偵測竟在跑：暫停卡片
            // 宣告必須為真，立即 suspend（保留浮窗）。
            if isRunning { suspendForBackground() }
            if !isRunning, !pipArmedForBackgroundSuspend {
                disarmPiP()
                return
            }
            cancelPiPNoStartWatchdog()
            pipPhase = .active
            pipFailureReason = nil
            pipPossible = true
            updatePiPWarningBanner()   // 暫停卡片橫幅同步
        case .stopped:
            cancelPiPNoStartWatchdog()
            // 回前景收窗/舊窗收起、排隊補武裝意圖仍有效：
            // 保留意圖等 disarmed 才重 arm（controller
            // 釋放前 arm 只會回 disarming），phase 回 idle
            // 不假裝顯示中；前景偵測保持運行。
            if pipPendingRearm, pipEnabled, isRunning,
               appState == .active {
                requestPiPDisarm()
                pipGeneration = nil
                pipPossible = nil
                pipUnconfirmedActiveGeneration = nil
                pipArmedForBackgroundSuspend = false
                pipPhase = .idle
                pipFailureReason = nil
                return
            }
            guard pipPhase == .active || pipPhase == .armed
            else {
                // phase 已非武裝/顯示但非前景偵測還在跑：
                // 窗已收起即停，不無浮窗續跑等 watchdog。
                if isRunning, appState != .active,
                   !authPendingInactive,
                   !pipBackgroundContinuationEligible {
                    suspendForBackground(force: true)
                }
                return
            }
            // 非前景被使用者收起/系統停止標 dismissed 誠實
            // 降級，不自動重浮；teardown 多工相機與 preview
            // attach，偵測在跑立即 force suspend（不只認
            // 續跑旗標，旗標未及設定亦即停）。前景停止
            // （回前景/手動）回 idle 保留多工供重武裝。
            if appState != .active {
                pipPendingRearm = false
                requestPiPDisarm()
                teardownPiPBackgroundContinuation()
                pipGeneration = nil
                pipPossible = nil
                pipUnconfirmedActiveGeneration = nil
                pipArmedForBackgroundSuspend = false
                pipPhase = .dismissed
                if isRunning, !authPendingInactive {
                    suspendForBackground(force: true)
                }
            } else {
                disarmPiP(clearPendingRearm: false)
            }
        case .failed(let reason):
            cancelPiPNoStartWatchdog()
            // retiring 舊輪浮起失敗而新一輪意圖已排隊：
            // 不標 failed 洗掉排隊意圖，等 disarmed 重 arm
            // 由新一輪結果結算；無排隊意圖才誠實標 failed
            // 保留文案，不自動重浮。
            if isRetiring, !isCurrent,
               pipPendingRearm, pipEnabled, isRunning,
               appState != .background {
                requestPiPDisarm()
                pipGeneration = nil
                pipPossible = nil
                pipUnconfirmedActiveGeneration = nil
                pipArmedForBackgroundSuspend = false
                pipPhase = .idle
                pipFailureReason = nil
                return
            }
            pipPendingRearm = false
            requestPiPDisarm()
            teardownPiPBackgroundContinuation()
            pipGeneration = nil
            pipPossible = false
            pipUnconfirmedActiveGeneration = nil
            pipArmedForBackgroundSuspend = false
            pipPhase = .failed
            pipFailureReason = reason
            // 浮起失敗且非前景偵測在跑：立即 force suspend，
            // 不無浮窗續跑（不只認續跑旗標；failed 文案
            // 保留回前景看）。前景失敗只降級不誤停偵測。
            if isRunning, appState != .active,
               !authPendingInactive {
                suspendForBackground(force: true)
            }
        case .possibleChanged(let isPossible):
            // 只認現行武裝的判定，retiring 舊輪不污染新輪
            // （retiring＋新武裝已在上方攔截；retiring 單獨
            // 存在且非前景無窗續跑者即停）。
            guard isCurrent else {
                if isRunning, appState == .background,
                   !pipBackgroundContinuationEligible {
                    suspendForBackground(force: true)
                }
                return
            }
            pipPossible = isPossible
            updatePiPWarningBanner()
            // possible=false 撤 armed 資格（資格判定要求
            // armed 須 possible==true）：前景只標待驗證，
            // arm 初值可能先 false 後 true，不立即 failed；
            // 真背景 armed 偵測在跑則立即 suspend 並縮短
            // no-start 空窗至 1 秒，不無浮窗續跑等期限。
            // active 已浮起不因 possible 變化收窗/停偵測。
            if !isPossible, pipPhase == .armed,
               appState == .background {
                if isRunning {
                    suspendForBackground(force: true)
                }
                if pipPhase == .armed {
                    schedulePiPNoStartWatchdog(delay: 1)
                }
            }
        case .disarmed:
            // controller 已釋放，現在才可安全重新 arm。
            cancelPiPNoStartWatchdog()
            pipRetiringGeneration = nil
            if isCurrent { pipGeneration = nil }
            let shouldRearm = pipPendingRearm
            pipPendingRearm = false
            let phaseBeforeDisarmed = pipPhase
            if shouldRearm, pipEnabled, isRunning,
               appState != .background {
                if pipPhase == .armed || pipPhase == .active {
                    pipPhase = .idle
                }
                pipUnconfirmedActiveGeneration = nil
                pipFailureReason = nil
                armPiPIfEnabled()
                return
            }
            // 無排隊意圖或意圖已失效（關開關/停偵測/背景）：
            // 不重 arm；failed/dismissed 文案保留，armed/
            // active 殘留回 idle，不假裝武裝/顯示中。
            if pipPhase == .armed || pipPhase == .active {
                pipPhase = .idle
            }
            if pipGeneration == nil {
                pipPossible = nil
                pipUnconfirmedActiveGeneration = nil
                pipArmedForBackgroundSuspend = false
            }
            // 背景中 controller 被釋放（逾時強制釋放/系統
            // 拆除）且無現行武裝、偵測還在跑：浮窗不存在
            // 即 force suspend，不無浮窗續跑（不只認續跑
            // 旗標；回前景收窗排隊重武裝已在上方返回）。
            if isRunning, appState == .background,
               pipGeneration == nil {
                if wasContinuing
                    || phaseBeforeDisarmed == .armed
                    || phaseBeforeDisarmed == .active {
                    pipPhase = .dismissed
                    pipFailureReason = "PiP 浮窗已關閉，背景偵測已停止"
                    teardownPiPBackgroundContinuation()
                }
                suspendForBackground(force: true)
            }
        }
    }

    /// 靜音只擋聲音，不擋震動（對齊網頁版）；再按取消。
    func toggleMute() {
        // A8b 引擎層：震動關閉（偵測中看實測就緒）時拒進入
        // 靜音，避免零警告通道；取消靜音永遠放行。
        if !muted, !(isRunning ? vibrationChannelReady : vibrationOn) {
            return
        }
        // 靜音變更使已發布 clear 失效（第5輪P1）：靜音中
        // 不可繼續顯示舊綠；取消靜音同理待新幀確認。
        invalidatePublishedState(reason: "靜音狀態已變更，重新確認中")
        if muted {
            muted = false; muteRemaining = 0
            mutedUntil = .distantPast
            muteTimer?.invalidate(); muteTimer = nil
            // 取消靜音：未送達暫停/恢復訊號立即補發，
            // 不被先前嘗試節流擋住（第4輪C P1）。
            lastPausedSignalAttemptAt = .distantPast
            lastResumeSignalAttemptAt = .distantPast
            retryPendingPauseResumeSignals()
            return
        }
        // 按靜音當下截斷正在播的警告聲（P1），不只擋之後的。
        sound.muteCurrentPlayback()
        mutedUntil = Date().addingTimeInterval(30)
        muted = true; muteRemaining = 30
        muteTimer?.invalidate()
        muteTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let remain = Int(ceil(self.mutedUntil.timeIntervalSinceNow))
                if remain <= 0 {
                    self.muted = false; self.muteRemaining = 0
                    self.muteTimer?.invalidate(); self.muteTimer = nil
                    // 靜音到期同取消靜音：未送達訊號立即補發。
                    self.lastPausedSignalAttemptAt = .distantPast
                    self.lastResumeSignalAttemptAt = .distantPast
                    self.retryPendingPauseResumeSignals()
                } else {
                    self.muteRemaining = remain
                }
            }
        }
    }

    /// 陀螺儀啟動/重啟：先 stop 再 start（watchdog 重啟
    /// 同路徑，只 start 不 stop 時舊註冊可能仍派送或新
    /// 註冊被忽略）。handler 在專屬 motionQueue 執行，
    /// 只寫 lock 保護的樣本環/lastMotionAtUptime/yaw；
    /// Published（tilt/roll/blindZone/motionReady/yawDeg）
    /// 節流後派回主執行緒——主執行緒被 WebUI/bridge 堵
    /// 住時樣本照常進環與幀 PTS 同步，不脫同步。
    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.stopDeviceMotionUpdates()
        motion.deviceMotionUpdateInterval =
            1.0 / SideWallDetector.parameters.imuUpdateHz
        motionLock.lock()
        motionSessionGeneration += 1
        let motionGeneration = motionSessionGeneration
        motionLock.unlock()
        motion.startDeviceMotionUpdates(to: motionQueue) {
            [weak self] data, _ in
            guard let self, let data else { return }
            let gravity = data.gravity
            let yaw = data.attitude.yaw * 180 / .pi
            // 光軸 = -z：tilt = atan2(|g 的 xy 投影|, -gz)
            // 為光軸與重力夾角補角、與 roll 無關；roll =
            // atan2(gx,-gy) 繞光軸旋轉、與 tilt 無關。
            let tilt = atan2(hypot(gravity.x, gravity.y),
                             -gravity.z) * 180 / .pi
            let roll = atan2(gravity.x, -gravity.y) * 180 / .pi
            let uptime = ProcessInfo.processInfo.systemUptime
            self.motionLock.lock()
            // 世代守衛：stop/start 前排隊舊樣本不寫入。
            guard motionGeneration == self.motionSessionGeneration
            else { self.motionLock.unlock(); return }
            self.lastMotionAtUptime = uptime
            if yaw.isFinite {
                if let lastYaw = self.lastYawSampleDeg {
                    var dy = yaw - lastYaw
                    while dy > 180 { dy -= 360 }
                    while dy < -180 { dy += 360 }
                    let dt = uptime - self.lastYawSampleUptime
                    if dt > 0.01 {
                        let rate = dy / dt
                        self.motionYawRateDegPerSec =
                            self.motionYawRateDegPerSec * 0.6
                            + rate * 0.4
                    }
                }
                self.lastYawSampleUptime = uptime
                self.lastYawSampleDeg = yaw
                self.motionYawDeg = yaw
            }
            // 樣本環以 data.timestamp 蓋章（host clock，
            // 與幀 PTS 同基準），每筆都記不受節流。
            self.motionSamples.append(IMUSample(
                t: data.timestamp.isFinite && data.timestamp > 0
                    ? data.timestamp : uptime,
                gravityX: gravity.x, gravityY: gravity.y,
                gravityZ: gravity.z,
                yawDeg: yaw.isFinite ? yaw : nil,
                attitudePitchDeg: data.attitude.pitch * 180 / .pi,
                attitudeRollDeg: data.attitude.roll * 180 / .pi))
            // 30Hz 下保留 90 筆 ≈ 3 秒（覆蓋幀齡+內插 bracket）。
            if self.motionSamples.count > 90 {
                self.motionSamples.removeFirst(
                    self.motionSamples.count - 90)
            }
            // PDR 分接（display-only）：userAcceleration
            // 模長步偵測/Weinberg、rotationRate 繞重力軸
            // 分量 gyro 航向、attitude yaw 磁力計量測
            // Kalman 融合。符號：yaw 增減與重力軸角速度
            // 關係以 -（rotationRate·ĝ）近似（attitude
            // yaw 繞 +z、重力朝 -z 世界），真機驗證符號；
            // 符號錯只影響幽靈位置不影響警告。
            let ua = data.userAcceleration
            let accelMag = hypot(hypot(ua.x, ua.y), ua.z)
            let rr = data.rotationRate
            let gMag = max(hypot(hypot(gravity.x, gravity.y),
                                 gravity.z), 0.001)
            let gyroYawRate = -(rr.x * gravity.x
                + rr.y * gravity.y + rr.z * gravity.z) / gMag
            let magAcc: Double? = data.magneticField.accuracy
                .rawValue >= 0
                ? Double(data.magneticField.accuracy.rawValue)
                    * 10 + 5 : nil
            self.pdr.ingest(
                t: uptime, accelMagG: accelMag,
                gyroYawRateRadS: gyroYawRate,
                magYawDeg: yaw.isFinite ? yaw : nil,
                magAccuracyDeg: magAcc)
            // Published 節流判定在 lock 內：10Hz 上限，
            // 傾角快速變化（≥2°）立即發布，首筆必發布。
            let shouldPublish =
                uptime - self.lastGyroPublishUptime >= 0.1
                || !(abs(tilt - self.lastGyroPublishTilt) < 2)
            if shouldPublish {
                self.lastGyroPublishUptime = uptime
                self.lastGyroPublishTilt = tilt
            }
            self.motionLock.unlock()
            guard shouldPublish else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.motionLock.lock()
                let current = motionGeneration
                    == self.motionSessionGeneration
                self.motionLock.unlock()
                guard current, self.isRunning else { return }
                if !self.motionReady { self.motionReady = true }
                if yaw.isFinite, self.yawDeg != yaw {
                    self.yawDeg = yaw
                }
                if abs(tilt - self.tiltDeg) >= 0.5 {
                    self.tiltDeg = tilt
                }
                if abs(roll - self.rollDeg) >= 0.5 {
                    self.rollDeg = roll
                }
                // 盲區算不出（nil）以 99 觸發降級，
                // fail-closed；含 roll 中央欄盲區。
                let blind = self.geometrySnapshot()
                    .blindZoneM(tiltDeg: tilt, rollDeg: roll,
                                uCenter: 0.5) ?? 99
                if blind != self.blindZoneM {
                    self.blindZoneM = blind
                }
            }
        }
    }

    // MARK: - 幀處理（camera queue 呼叫，轉推論 queue，忙碌丟幀）

    /// 深度到期廉價檢查（depthLock）：供 handleFrame 分接
    /// 前判斷，避免每幀做 IMU 配對。scheduleDepthIfDue
    /// 內仍完整把關，此處只是省工。
    private nonisolated func depthOfferDue(now: TimeInterval) -> Bool {
        depthLock.lock(); defer { depthLock.unlock() }
        return !depthInFlight && depthPhysicalInFlight == 0
            && now >= nextDepthAttemptAt
    }

    /// handleFrame 分接深度排程（20fps 目標，見 handleFrame
    /// 註解）。姿態/設定取法與 processFrame 同源：IMU 以
    /// PTS 配對、設定走 lock 快照；任一不成立不排深度，
    /// 偵測路徑不受影響。buffer 由 depthQueue 持有至推論
    /// 完成，物理在飛上限 1（scheduleDepthIfDue 把關），
    /// 不餓死相機 buffer pool。
    private nonisolated func offerDepthFrame(
        _ buffer: CVPixelBuffer, info: CameraSession.FrameInfo,
        stamp: FrameStamp) {
        let settings = currentSettingsSnapshot()
        guard settings.running, !settings.interrupted,
              settings.depthOn, depth.isReady else { return }
        // PiP 背景 GPU 深度閘門（v1.54）：背景不排 GPU
        // 深度（iOS 背景 GPU 受限，prediction 可能失敗/
        // 卡死）；廉價先擋，省 IMU 配對。scheduleDepthIfDue
        // 內同閘門為唯一 choke point（processFrame 後備
        // offer 亦擋）。不推進 nextDepthAttemptAt，回前景
        // 第一幀即到期自動恢復；期間深度圖過期由 publish
        // 誠實降級（見 publish 背景 GPU 深度文案）。
        if settings.appInBackground, depthBackendUsesGPU() {
            return
        }
        let captureNow = Date().timeIntervalSince1970
            - max(0, ProcessInfo.processInfo.systemUptime
                  - info.receivedUptime)
            - stamp.ptsDelay
        guard depthOfferDue(now: captureNow) else { return }
        let motionRefT = info.ptsSeconds.isFinite
            && info.ptsSeconds > 0
            ? info.ptsSeconds : info.receivedUptime
        motionLock.lock()
        let paired = AttitudeCorrection.pair(
            samples: motionSamples, atPTS: motionRefT,
            params: SideWallDetector.parameters
                .imuPairingParameters)
        motionLock.unlock()
        guard let paired,
              paired.correction.pairingDeltaSec <= 0.3,
              paired.correction.tiltDeg.isFinite,
              paired.correction.rollDeg.isFinite,
              settings.height.isFinite, settings.fov.isFinite,
              settings.scale.isFinite,
              settings.tiltBias.isFinite else { return }
        scheduleDepthIfDue(
            buffer: buffer, now: captureNow,
            scale: settings.scale,
            scaleCalibrated: settings.scaleCalibrated,
            scaleCalibratedModelVersion:
                settings.scaleCalibratedModelVersion,
            targetFps: settings.hot.depthTargetFps,
            pose: DepthCapturePose(
                tiltDeg: paired.correction.tiltDeg,
                rollDeg: paired.correction.rollDeg,
                phoneHeightM: settings.height,
                longEdgeFovDeg: settings.fov,
                streamWidth: Double(CVPixelBufferGetWidth(buffer)),
                streamHeight: Double(CVPixelBufferGetHeight(buffer)),
                yawDeg: paired.yawDeg,
                correction: paired.correction,
                tiltBiasDeg: settings.tiltBias,
                fovKnowledge: settings.fovKnowledge,
                calibration: settings.calibration,
                geometryCalibrated: settings.geometryCalibrated,
                hardwareFovDeg: settings.hardwareFov),
            generation: stamp.generation)
    }

    private nonisolated func handleFrame(
        _ buffer: CVPixelBuffer, info: CameraSession.FrameInfo) {
        // P0 #7＋第5輪整合：PTS/generation/launchEpoch/
        // receivedUptime 全取 CameraSession 蓋章，publish
        // 綁 (generation, launchEpoch) 重驗。
        let ptsSec = info.ptsSeconds
        let hostNow = CMTimeGetSeconds(
            CMClockGetTime(CMClockGetHostTimeClock()))
        let rawDelay = hostNow - ptsSec
        let stamp = FrameStamp(
            ptsSeconds: ptsSec,
            receivedUptime: info.receivedUptime,
            ptsDelay: (rawDelay.isFinite && rawDelay >= 0)
                ? min(rawDelay, 2.0) : 0,
            generation: currentGeneration(),
            cameraGeneration: info.generation,
            launchEpoch: info.launchEpoch)
        // 首幀耗時（F1 一次性）：prepare 後多久收到首幀、
        // 當下模型 ready 與否，查證 UI/首幀不被載入堵住。
        busyLock.lock()
        let isFirstFrame = firstFrameUptime == 0
        if isFirstFrame {
            firstFrameUptime =
                ProcessInfo.processInfo.systemUptime
        }
        let firstFrameAt = firstFrameUptime
        let prepareAt = prepareUptime
        busyLock.unlock()
        if isFirstFrame {
            let line = "first frame timing"
                + " afterPrepareMs="
                + "\(prepareAt > 0 ? Int((firstFrameAt - prepareAt) * 1000) : -1)"
                + " detectorReady=\(detector.isReady)"
                + " depthReady=\(depth.isReady)"
            Self.log.info("\(line, privacy: .public)")
            Task { @MainActor in
                WebDiagnostics.shared.log(line)
            }
        }
        // 深度 20fps 解耦（Howard 2026-12-21）：偵測節流
        // 上限 15fps，深度若只掛 processFrame 永遠到不了
        // 目標 fps。故在推論節流前以相機幀率（30fps）分接
        // 深度排程；scheduleDepthIfDue 內有 inFlight/到期
        // 把關，多數幀在此廉價返回。只在到期時才做 IMU
        // 配對，配對失敗不排（processFrame 會 fail-closed）。
        offerDepthFrame(buffer, info: info, stamp: stamp)
        busyLock.lock()
        if inferenceBusy { busyLock.unlock(); return }
        // fps 上限：偵測目標 detectionTargetFps（熱更新
        // 可調，bundled 預設 15、熱更新 -70 起 20）；
        // 過熱不降速（Howard
        // 2026-12-21 確認）：thermalState 不封頂，系統
        // 硬體節流造成的實際 fps 下跌由 fps<3 降級與
        // 雷達實時 fps 顯示誠實呈現。丟新幀不是舊幀，
        // 幀齡不受影響。
        // 相位鎖定（v1.54，鏡像深度端 dueAt）：到期時刻
        // 逐 interval 推進，不以接受時刻重算，30fps
        // 格點下 20fps 目標接受間隔交替 66.7/33.3ms。
        // busy 拒幀（上方 inferenceBusy 返回）不推進
        // 到期時刻：推論慢時到期時刻停在過去、busy 一
        // 釋放下一幀立即接受，不額外疊加節流延遲造成
        // 偵測空窗（空窗期間 publish 年齡/fps 降級照常
        // 把關，不假安全）。接受遲到超過一個 interval
        // （busy 卡頓/啟動）則重定相位為 uptime+interval，
        // 丟棄錯過的格點、不追趕連發把 fps 衝過上限。
        let detectionTarget = currentSettingsSnapshot()
            .hot.detectionTargetFps
        let detectionFps = detectionTarget.isFinite
            ? min(max(detectionTarget, 1), 20) : 15
        let interval: TimeInterval = 1.0 / detectionFps
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime < nextDetectionDueUptime {
            busyLock.unlock(); return
        }
        let dueAt = nextDetectionDueUptime
        nextDetectionDueUptime = uptime - dueAt > interval
            ? uptime + interval
            : dueAt + interval
        inferenceBusy = true
        inferenceBusySince = uptime
        inferenceAttemptID += 1
        let attemptID = inferenceAttemptID
        let epoch = inferenceEpoch
        let queue = inferenceQueue
        busyLock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            // P0：舊幀（排隊塞車使幀齡 >0.7 秒）不進推論，watchdog
            // 會降級；用舊畫面算出的 clear 是假安全。推論後 publish
            // 還會再驗一次幀齡（推論本身也耗時）。
            if stamp.age() <= FrameStamp.maxAge {
                self.processFrame(buffer, frame: stamp, epoch: epoch)
            }
            self.busyLock.lock()
            if attemptID == self.inferenceAttemptID {
                // 現行嘗試完成：釋放 busy、自癒退避歸零。
                self.inferenceBusy = false
                self.inferenceBusySince = 0
                self.consecutiveInferenceHeals = 0
                self.nextInferenceHealAt = 0
            } else if self.abandonedInferenceTasks > 0 {
                // 已被自癒/session 切換放棄的舊任務晚返回：
                // 只回收放棄計數，不可清掉新嘗試的 busy。
                self.abandonedInferenceTasks -= 1
            }
            self.busyLock.unlock()
        }
    }

    /// 現行推論 epoch 核對（busyLock）：自癒換 epoch 後，舊
    /// 任務即使從卡死返回，也在下一個核對點中止，不與新
    /// queue 並行改 tracks/publish。
    private nonisolated func isCurrentInferenceEpoch(_ epoch: Int) -> Bool {
        busyLock.lock(); defer { busyLock.unlock() }
        return epoch == inferenceEpoch
    }

    /// 推論卡死自癒（watchdog 每 0.25 秒呼叫，主執行緒）：
    /// busy 超過門檻先誠實降級（applyNotReady＋暫停訊號，
    /// 不假裝偵測中），再放棄卡死任務、換新 serial queue、
    /// 強制釋放 busy，讓下一幀在新管線推論；同時背景重載
    /// bundle 偵測模型（新 MLModel 實例，ANE/模型楔死時舊
    /// 實例可能持續卡死；僅限 bundle 版，熱更新模型不被
    /// 降級取代；重載失敗保留舊模型）。退避與放棄上限把關，
    /// 不重建風暴、不無界疊加卡死任務。退避/上限期間維持
    /// 降級文案，不沉默也不假裝恢復。
    private func healInferenceIfStalled() {
        let uptime = ProcessInfo.processInfo.systemUptime
        busyLock.lock()
        let stalledAttempt = inferenceBusy
            && uptime - inferenceBusySince > Self.inferenceStallTimeout
            ? inferenceAttemptID : nil
        busyLock.unlock()
        guard let stalledAttempt else { return }
        // 自癒前誠實降級：先轉 notReady 再動管線。已是此
        // 降級文案時不重複 apply（退避期間每 0.25 秒重套
        // 只會讓 Published 空轉；暫停訊號節流在
        // applyNotReady/signalPausedIfNeeded 內）。
        if degradedReasons != ["推論卡死，正在重建偵測"] {
            applyNotReady("推論卡死，正在重建偵測")
        }
        busyLock.lock()
        // 降級期間舊任務可能已返回或已被 session 切換放棄：
        // 序號不符就不重複放棄。
        guard inferenceBusy,
              inferenceAttemptID == stalledAttempt,
              uptime - inferenceBusySince > Self.inferenceStallTimeout
        else { busyLock.unlock(); return }
        guard uptime >= nextInferenceHealAt,
              abandonedInferenceTasks < Self.maxAbandonedInferenceTasks
        else {
            // 退避中或放棄額度用盡：維持上方降級，watchdog
            // 後續 tick 再試，不疊加、不洗版。
            busyLock.unlock(); return
        }
        abandonedInferenceTasks += 1
        inferenceAttemptID += 1   // 作廢舊任務的完成記帳
        inferenceEpoch += 1       // 舊任務返回後在核對點中止
        inferenceBusy = false
        inferenceBusySince = 0
        nextDetectionDueUptime = 0   // 下一幀立即進新管線
        inferenceQueue = DispatchQueue(
            label: "pedestrian.inference", qos: .userInitiated)
        consecutiveInferenceHeals += 1
        let heals = consecutiveInferenceHeals
        nextInferenceHealAt = uptime
            + min(30.0, 5.0 * pow(2.0, Double(min(heals - 1, 3))))
        busyLock.unlock()
        Self.log.error("inference stalled over \(Self.inferenceStallTimeout) s; abandoned task (\(heals) consecutive heals), rebuilt inference queue")
        // 背景重載 bundle 模型換新實例（compile/smoke 可能
        // 數秒，不可堵主執行緒）；與 watchdog 模型重試共用
        // modelRetryInFlight 防重複派工。smoke 若也卡死，該
        // 背景執行緒與旗標被佔用，後續重載不再疊加，狀態
        // 維持降級（殘留風險，見報告）。
        if !modelRetryInFlight,
           detector.modelVersion == "bundled-yolo26n"
               || detector.modelVersion.hasPrefix("downloaded-") {
            dispatchModelLoad(needDetector: true,
                              needDepth: false)
        }
    }

    /// session 切換（start/stop）時放棄在途推論：舊 session
    /// 卡死任務不可堵住新 session 的 serial queue。busy 時
    /// 換 epoch＋新 queue 並計入放棄額度（物理上限跨
    /// session 不變）；退避歸零，使用者重啟是明確恢復動作，
    /// 不被上一 session 的自癒退避拖住。
    private func abandonInferenceForSessionChange() {
        busyLock.lock()
        // 放棄額度用盡時不放棄：保留 busy/舊 queue，新
        // session 幀被丟、watchdog 誠實降級，等舊任務返回
        // 回收額度——反覆 start/stop 不可無界疊加卡死任務。
        if inferenceBusy,
           abandonedInferenceTasks < Self.maxAbandonedInferenceTasks {
            abandonedInferenceTasks += 1
            inferenceAttemptID += 1
            inferenceEpoch += 1
            inferenceBusy = false
            inferenceBusySince = 0
            inferenceQueue = DispatchQueue(
                label: "pedestrian.inference", qos: .userInitiated)
        }
        consecutiveInferenceHeals = 0
        nextInferenceHealAt = 0
        busyLock.unlock()
    }

    /// 在 inferenceQueue 上執行：偵測先行 → 融合（用上一張新鮮深度圖）
    /// → 發布主執行緒；深度在 depthQueue 非同步降頻更新，不擋本幀。
    private nonisolated func processFrame(_ buffer: CVPixelBuffer, frame: FrameStamp, epoch: Int) {
        // 分段計時（v1.54 診斷）：只量測不進決策；
        // detect/scan/側牆分段由下方各段填入，publish
        // 前聚合（見 recordFrameTiming）。提早返回幀
        // （notReady/換版）不計入，avg 只反映完整幀。
        let timingFrameStart = ProcessInfo.processInfo.systemUptime
        var timingDetect: TimeInterval = 0
        var timingScan: TimeInterval?
        var timingSideWall: TimeInterval?
        // 已被自癒/session 切換放棄的舊 epoch 任務：入口即
        // 中止，不碰 tracks（新 queue 可能已在並行處理）。
        guard isCurrentInferenceEpoch(epoch) else { return }
        // 幀時刻而非推論開始時刻（第4輪A P0-1）：舊版以
        // processFrame 開始的 Date() 當 now，排隊/推論耗時
        // 被算成「剛擷取」——深度圖 captureT 晚蓋章使舊圖
        // 冒充新圖、圖齡補償少算、track lastSeen/coasting
        // 年齡全被低估。以幀接收 uptime 換算 epoch 為全幀
        // 唯一時間基準（publish 另以幀齡把關新鮮度）。
        let now = Date().timeIntervalSince1970
            - max(0, ProcessInfo.processInfo.systemUptime
                  - frame.receivedUptime)
        // 真擷取時刻（第5輪P0-5）：再扣 PTS 佇列延遲。
        // 深度 captureT 用此值；track 時間仍用 now（收到
        // 時刻）保持幀間一致，圖齡 = now - captureT 因此
        // 含佇列延遲，不再低估可達 0.7 秒。
        let captureNow = now - frame.ptsDelay
        // 設定快照（主執行緒讀取後傳入，避免跨執行緒讀 @Published）
        // 傾角/roll 取幀接收時刻最近樣本（P0-12 同步）；樣本距幀
        // >0.3 秒視為無同步傾角，fail-closed 不發布。
        motionLock.lock()
        // 以幀 PTS 取樣（第5輪整合）：motion 樣本以
        // data.timestamp 蓋章與 PTS 同基準；PTS 異常時
        // 退回接收時刻比對（樣本 t 亦可能為 uptime 退回值）。
        let motionRefT = frame.ptsSeconds.isFinite
            && frame.ptsSeconds > 0
            ? frame.ptsSeconds : frame.receivedUptime
        // IMU 配對：PTS 前後樣本夾住且間隔夠小 → gravity
        // 內插；否則最近樣本，延遲超門檻標 uncorrected。
        let paired = AttitudeCorrection.pair(
            samples: motionSamples, atPTS: motionRefT,
            params: SideWallDetector.parameters
                .imuPairingParameters)
        let yawRateSnapshot = motionYawRateDegPerSec
        motionLock.unlock()
        guard let paired,
              paired.correction.pairingDeltaSec <= 0.3 else {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("陀螺儀與畫面不同步，警告暫停")
            }
            return
        }
        // 設定快照 lock 讀取（主執行緒變更時整組刷新）：
        // 不再 DispatchQueue.main.sync 同步等主執行緒，
        // 主執行緒忙碌不卡推論管線。
        let settings = currentSettingsSnapshot()
        let snap = (running: settings.running,
            interrupted: settings.interrupted,
            generation: currentGeneration(),
            tilt: paired.correction.tiltDeg,
            roll: paired.correction.rollDeg,
            correction: paired.correction,
            height: settings.height, fov: settings.fov,
            scale: settings.scale,
            scaleCalibrated: settings.scaleCalibrated,
            scaleCalibratedModelVersion:
                settings.scaleCalibratedModelVersion,
            geometryCalibrated: settings.geometryCalibrated,
            tiltBias: settings.tiltBias,
            yaw: paired.yawDeg, yawRate: yawRateSnapshot,
            walk: settings.walk, depthOn: settings.depthOn,
            hot: settings.hot,
            fovKnowledge: settings.fovKnowledge,
            calibration: settings.calibration,
            hardwareFov: settings.hardwareFov)
        guard isCurrentInferenceEpoch(epoch) else { return }
        guard snap.running, !snap.interrupted,
              snap.generation == frame.generation else { return }
        // 成對換版原子閘門：swapping 期間不推論（防新
        // 偵測框融合舊深度圖的瞬時混搭）；本幀綁定換版
        // 世代，detect 後/publish 前世代已變即中止。
        let swapState = currentModelSwapState()
        guard !swapState.swapping else {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("模型切換中，警告暫停")
            }
            return
        }
        let swapGeneration = swapState.generation
        // NaN 設定 fail-closed（第5輪P1）：任一幾何輸入
        // 非有限值不進運算（NaN 比較恆 false 會靜默放行）。
        guard snap.tilt.isFinite, snap.roll.isFinite,
              snap.height.isFinite, snap.fov.isFinite,
              snap.scale.isFinite, snap.walk.isFinite,
              snap.tiltBias.isFinite else {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("感測或設定數值異常，警告暫停")
            }
            return
        }
        guard detector.isReady else {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("辨識模型未載入")
            }
            return
        }

        let w = Double(CVPixelBufferGetWidth(buffer))
        let h = Double(CVPixelBufferGetHeight(buffer))
        var geo = GroundGeometry(config: GeometryConfig(
            phoneHeightM: snap.height, longEdgeFovDeg: snap.fov,
            tiltBiasDeg: snap.tiltBias,
            calibrated: snap.geometryCalibrated,
            calibration: snap.calibration,
            fovKnowledge: snap.fovKnowledge,
            hardwareLongEdgeFovDeg: snap.hardwareFov))
        geo.streamWidth = w; geo.streamHeight = h

        // P0 #4 偵測先行：先跑偵測，深度排到獨立 depthQueue 非同步
        // 執行（見 scheduleDepthIfDue），本幀融合用上一張新鮮深度圖
        // （1.2 秒內，DepthMap.isFresh）。舊版深度同步排在偵測前同 serial queue，
        // 失敗又每幀重試，深度一壞偵測全停。
        // detectBatch 原子取得飽和旗標（整合接線）：候選因
        // prefix/kept 上限截斷或近距候選被丟棄時
        // batch.saturated=true，下方初始化 obstacleSaturated
        // 降級＋擋方向，不把截斷清單當完整場景給閃避方向。
        // 標籤挑選門檻與本幀進場判定同源（snap.hot）：
        // 熱更新調低/調高門檻不被 Detector 內建值繞過。
        let timingDetectStart = ProcessInfo.processInfo.systemUptime
        let detectedBatch = detector.detectBatch(
            pixelBuffer: buffer,
            vehicleThreshold: snap.hot.vehicleNightThreshold,
            personThreshold: snap.hot.personThreshold)
        timingDetect = ProcessInfo.processInfo.systemUptime
            - timingDetectStart
        // detect 是主要卡死點（ANE/模型楔死）：返回後核
        // epoch，被自癒放棄者丟棄結果、不排深度、不改
        // tracks、不 publish，新管線已接手。
        guard isCurrentInferenceEpoch(epoch) else { return }
        // detect 期間成對換版已開始/完成：本幀偵測框屬
        // 舊世代，不得與新版深度圖融合或 publish。
        let swapAfterDetect = currentModelSwapState()
        guard !swapAfterDetect.swapping,
              swapAfterDetect.generation == swapGeneration else {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("模型切換中，警告暫停")
            }
            return
        }
        // Q6 late-result generation 把關：batch 世代
        // 與 Detector 現行世代不符（推論中換模型/
        // path）整批丟棄，不進追蹤（Detector 內亦
        // 把關，此為警告層第二道）。
        if let detectedBatch,
           detectedBatch.generation != detector.loadGeneration {
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("模型切換中，警告暫停")
            }
            return
        }
        guard let detectedBatch else {
            // P0：推論失敗 != 前方無障礙，fail-closed。舊 generation 的
            // 失敗也不可打掉新 session 的狀態。
            Task { @MainActor in
                guard self.currentGeneration() == frame.generation,
                      self.isRunning else { return }
                self.applyNotReady("辨識推論失敗")
            }
            return
        }
        // 深度快照（上一張成功圖，1.2 秒內才算新鮮；退避期間圖過期
        // → depthFresh=false → publish 降級，不假裝深度還在）＋
        // 到期就非同步排下一張（目標 depthTargetFps 預設
        // 20、過熱不降速，失敗指數退避；見 scheduleDepthIfDue）。
        // 主排程在 handleFrame 分接（偵測 15fps 節流前），
        // 此處為配對失敗時的後備 offer。
        // 深度圖與擷取姿態成對取（第3輪整合）：本幀融合/未知
        // 掃描用擷取姿態換算舊圖，不用當下 snap.tilt/roll。
        let depthSnapshot = snap.depthOn ? freshDepthSnapshot(now: now) : nil
        let depthMap = depthSnapshot?.map
        let depthPose = depthSnapshot?.pose
        let depthGeo = depthPose?.geometry
        // 姿態閘門（舊圖套新框）：深度圖是擷取當下視角的
        // 像素陣列，本幀 bbox 是當下視角座標；兩者之間無
        // 重投影，轉頭 15° 時拿新框在舊圖取樣會落到背景
        // 報遠，wideFlat 真障礙更會因「深度無近物證據」被
        // 當地面紋理丟棄。Δyaw/Δtilt/Δroll 任一 >6°（或
        // yaw 任一邊未量測、無法證明對齊）舊圖不套新框：
        // 距離退回純幾何並標不確定（見 src 註記），wideFlat
        // 把關亦不可用缺席的深度證據丟框。未知層是擷取
        // 座標系區塊、發出時有 heading 旋轉補償，不受此
        // 閘門（Δyaw>40° 旋轉不可信時另標不確定，見下）。
        let depthPoseGated: Bool = {
            guard let depthPose else { return false }
            guard let curYaw = snap.yaw,
                  let capYaw = depthPose.yawDeg,
                  curYaw.isFinite, capYaw.isFinite else {
                return true
            }
            var dYaw = curYaw - capYaw
            while dYaw > 180 { dYaw -= 360 }
            while dYaw < -180 { dYaw += 360 }
            return abs(dYaw) > 6
                || abs(snap.tilt - depthPose.tiltDeg) > 6
                || abs(snap.roll - depthPose.rollDeg) > 6
        }()
        if snap.depthOn, depth.isReady {
            scheduleDepthIfDue(
                buffer: buffer, now: captureNow,
                scale: snap.scale,
                scaleCalibrated: snap.scaleCalibrated,
                scaleCalibratedModelVersion: snap.scaleCalibratedModelVersion,
                targetFps: snap.hot.depthTargetFps,
                pose: DepthCapturePose(
                    tiltDeg: snap.tilt, rollDeg: snap.roll,
                    phoneHeightM: snap.height,
                    longEdgeFovDeg: snap.fov,
                    streamWidth: w, streamHeight: h,
                    yawDeg: snap.yaw, correction: snap.correction,
                    tiltBiasDeg: snap.tiltBias,
                    fovKnowledge: snap.fovKnowledge,
                    calibration: snap.calibration,
                    geometryCalibrated: snap.geometryCalibrated,
                    hardwareFovDeg: snap.hardwareFov),
                generation: frame.generation)
        }
        // P0 #5 多目標追蹤：候選（續命門檻粗篩）→ IoU 一對一關聯 →
        // 已關聯 track 以低門檻續命、未關聯者須過高門檻才建新 track →
        // 未關聯 track 逐一 coasting。平滑/歷史只在各自 track 內，
        // 同側兩物（5m＋2m）不再共用平滑鍵互相污染造假 TTC。
        var result: [Obstacle] = []
        // 類別白名單單一來源在 Detector.superClass(of:)：偵測器只發出
        // 障礙相關類別，此處不再維護第二份清單（舊清單漏 train/couch/
        // 動物等，偵測器認得卻在警告層被丟棄，是系統性漏檢）。
        var candidates: [TrackCandidate] = []
        let detections = detectedBatch.detections
        // 飽和旗標（第5輪P1＋整合接線）：以 Detector 本幀
        // batch.saturated 初始化，未知達上限/maxTracks 拒絕/
        // 候選過多截斷再 OR 進來，不可沉默，隨 publish
        // 降級+擋方向。
        var obstacleSaturated = detectedBatch.saturated
            || detectedBatch.detections.contains(where: \.saturated)
        // Q6 generation/backend/score-path 切換清
        // tracks/pending/unknown/saturation（深度
        // snapshot 由 beginModelSwap 清）：舊模型
        // 確認/遲滯不沿用到新世代，本幀候選以
        // provisional/新 track 重新確認。
        if let lastGen = lastDetectionGeneration,
           lastGen != detectedBatch.generation
            || (lastDetectionScorePath != nil
                && lastDetectionScorePath
                    != detectedBatch.scorePath) {
            tracks = []
            pendingEntries = []
            unknownTracks = []
            unknownCoast = []
            unknownCached = []
            unknownScanSaturated = false
            unknownLaneUnevaluableLeft = false
            unknownLaneUnevaluableRight = false
            unknownSidePlaneBlockedLeft = false
            unknownSidePlaneBlockedRight = false
            unknownDropOffUnevaluable = false
            unknownCoverageBands = []
            unknownRejectedWideLaneBlock = false
            unknownSaturatedNear = false
            unknownConfirmation.reset(
                generation: detectedBatch.generation)
        }
        lastDetectionGeneration = detectedBatch.generation
        lastDetectionScorePath = detectedBatch.scorePath
        // 幀間隔（遲滯時間天花板用）：低 fps 時
        // 幀數門檻換算時間上限，不砍相機幀率。
        let frameInterval = lastProcessFrameT.map {
            now - $0
        } ?? 0.1
        lastProcessFrameT = now
        func effectiveFrames(_ frames: Int,
                             ceilingSeconds: Double) -> Int {
            guard frameInterval > 0.05,
                  frameInterval.isFinite else {
                return max(1, frames)
            }
            return min(max(1, frames),
                       max(1, Int(ceil(
                           ceilingSeconds / frameInterval))))
        }
        // trigger 3 幀在 4fps = 0.75s 延遲：天花板
        // 0.45s → 2 幀；cancel 5 幀天花板 0.9s
        // （與 coastSeconds 同窗）；熱參數仍為上限，
        // 高 fps 行為不變。
        let effectiveTriggerFrames = effectiveFrames(
            snap.hot.warningTriggerFrames,
            ceilingSeconds: 0.45)
        let effectiveCancelFrames = effectiveFrames(
            snap.hot.warningCancelFrames,
            ceilingSeconds: TrackingConfig.coastSeconds)
        // P0 #6：盲區與傾角感知過濾下限同源於本幀 geo，迴圈外算一次。
        // 最遠保留 10m（v24 distMax）：7–10m 先建歷史，
        // 快速接近目標進警告區時已有 track，不冷啟動遲到。
        // 中央欄盲區供降級判定（走廊中心）；框底裁切上限另用
        // 框所在欄（columnBlindM）。
        // 盲區 NaN/inf 一律視為算不出（nil→下游 99 哨兵
        // 降級），不可讓 NaN 進 max/min 比較靜默失效
        // （Swift max(NaN, x) 回 NaN、> 門檻恆 false）。
        let blindM = geo.blindZoneM(tiltDeg: snap.tilt,
                                    rollDeg: snap.roll, uCenter: 0.5)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        // 逐框 minVBottom（第5輪整合，Geometry 新 API）：
        // 框 u 範圍內最寬鬆欄的 10m 地面 v 為下限；nil =
        // 幾何不可評估，該框不進候選（fail-closed，
        // 不退回中央欄舊門檻）。
        func minVBottomFor(det: Detection) -> Double? {
            geo.minVBottom(uLeft: Double(det.bbox.minX),
                           uRight: Double(det.bbox.maxX),
                           tiltDeg: snap.tilt, rollDeg: snap.roll,
                           maxDistanceM: TrackingConfig.maxDistanceM)
        }
        // 近距低信心/tooClose 被丟棄不可沉默（fail-closed）：
        // 丟棄前先判近距證據，成立即標 obstacleSaturated，
        // publish 降級擋綠＋擋閃避方向（方向轉 stop 並明示
        // 理由，不給方向也不沉默）。近距代理：tooClose/
        // 框底裁切本身即貼近證據；尚無距離時以大框代理
        // （高≥0.4 或寬≥0.6 的框在窄 hfov 下必為近物或
        // 大型近物，遠距小框低信心維持丟棄不擾民）。
        func markSaturatedIfNearDiscard(_ det: Detection,
                                        nearM: Double? = nil) {
            if det.tooClose || det.clippedBottom
                || (nearM.map { $0 <= 2.5 } ?? false)
                || det.bbox.height >= 0.4
                || det.bbox.width >= 0.6 {
                obstacleSaturated = true
            }
        }
        for det in detections {
            // 框底裁切證據（Detector 旗標＋幾何貼邊判定，
            // 任一成立即裁切，fail-closed）：在此先算，
            // 供下方所有丟棄點共用，不可等距離融合段才
            // 知道而在前面先被信心/形狀門檻丟掉。
            let bottomClippedEvidence = det.clippedBottom
                || geo.isBottomClipped(
                    vBottom: Double(det.bbox.maxY))
            // tooClose/bottomClipped 本身即無條件近距證據
            // （真實距離 ≤ 盲區）：低信心亦然，不受續命/
            // 形狀/minV/wideFlat/進場門檻丟棄，一律進
            // 候選、未關聯時以 provisional 發出（見進場
            // 段 lowConfidenceClipped）。只標飽和降級
            // 不夠——近物在眼前須有障礙物進清單擋車道
            // 並給聲震，不可只有降級文案。
            let clippedNearEvidence = det.tooClose
                || bottomClippedEvidence
            // score 非有限值是損壞偵測，不是低信心：
            // fail-closed 標飽和丟棄，不進 provisional。
            guard det.score.isFinite else {
                markSaturatedIfNearDiscard(det)
                continue
            }
            // 只以續命門檻粗篩；進場門檻在關聯後判斷（新物體才需要）。
            // 低於續命門檻的近距框丟棄前標飽和，不可近距
            // 低信心直接消失還給綠/給方向；tooClose/
            // bottomClipped 豁免續命門檻（無條件近距證據）。
            guard det.score >= TrackingConfig.sustainScore
                    || clippedNearEvidence else {
                markSaturatedIfNearDiscard(det)
                continue
            }
            // 框合理性：太扁/太寬多半是地面紋理。框底邊下限改傾角感知
            // （P0 #6）：舊寫死 maxY > 0.25 在 tilt=58° 把最遠警告截在
            // 約 3.6m，4.5m 接近警告永遠等不到框；反推下限後 58° 看到
            // 10m、角度越直自動收緊，地平線假框仍被擋。
            let bw = det.bbox.width, bh = det.bbox.height
            // 長寬比以像素計：串流 720×1280，正規化座標的 bw/bh 把
            // 直向拉長 1280/720≈1.78 倍，舊門檻 <4 實際只允許像素比
            // <2.25，寬扁的真障礙（橫停機車/長椅）被誤殺。像素比 <4
            // 才是原意。det.tooClose（框寬飽和貼臉）豁免寬度上限，
            // 貼臉大障礙不可因太寬被丟棄。
            let pixelAspect = (Double(bw) * w) / max(Double(bh) * h, 1)
            // 寬扁障礙不可一刀切（第2輪A P0-5）：長椅、橫停機車、
            // 躺臥的人、車側面像素比可達 4–8，舊門檻 <4 全數誤殺。
            // 寬扁框先放行到融合後，再以深度確認/高信心把關
            // （見下方 wideFlat 檢查），地面紋理假框多半低信心
            // 且深度無近物證據。極端扁（≥10）仍直接擋。
            let wideFlat = pixelAspect >= 4
            // tooClose 寬扁豁免（第3輪整合）：貼臉框寬飽和、
            // 高只剩一條時像素比可 ≥10、bh 可 <0.025，舊 guard
            // 在 wideFlat 豁免之前就把貼臉障礙丟掉。tooClose
            // 已由 Detector 以「底邊裁切＋寬/高飽和」把關，
            // 寬扁形狀不再帶資訊，不可再以形狀丟棄。
            // bw 下限同樣豁免 tooClose（第4輪A P1-1）：高飽和
            // 貼臉窄物（柱子/門框寬 <0.02）舊版在此被丟棄，
            // 第3輪只豁免了 bh/bw 上限/寬扁比、漏了寬下限。
            // 形狀/minV 豁免擴及 bottomClipped（不只
            // tooClose）：裁切框底在畫面下緣，形狀與
            // minV（10m 地面線）皆不帶距離資訊，距離
            // 只知 ≤ 盲區；minV 算不出（幾何不可評估）
            // 亦不可丟棄近距證據，改以盲區上限/danger
            // 半徑上限進 provisional（見融合段 cap）。
            let minV = minVBottomFor(det: det)
            guard clippedNearEvidence || bw >= 0.02,
                  clippedNearEvidence || bh >= 0.025,
                  clippedNearEvidence || bw < 0.98,
                  clippedNearEvidence || pixelAspect < 10,
                  clippedNearEvidence
                    || (minV.map {
                        Double(det.bbox.maxY) >= $0
                    } ?? false) else {
                // 形狀/minV 丟棄：近距大框標飽和擋綠/
                // 擋方向，不沉默丟棄。
                markSaturatedIfNearDiscard(det)
                continue
            }

            // 框底接觸估計（P0 修復 bottomEdgeEstimate）：
            // roll 接觸線斜率補償＋同點取樣——舊版沿軸對齊
            // 框底邊取最近點，roll 25° 寬牆真距 3m 取到空角
            // 約 1.5–1.9m 假 danger，lat 又取框中心不同點。
            // 框底可能非接地（0.8m 樹籬遮行人真距 2m、接地
            // 假設計算 7.33m）由反推框頂高度/高寬比判定，
            // 標不確定且等級改用保守下界（見 levelFactor），
            // 不再只折減 12%/8% 就當量測值。
            let contact = Self.bottomContactParams(det)
            let geoEst = geo.bottomEdgeEstimate(
                uLeft: Double(det.bbox.minX),
                uRight: Double(det.bbox.maxX),
                vTop: Double(det.bbox.minY),
                vBottom: Double(det.bbox.maxY),
                tiltDeg: snap.tilt, rollDeg: snap.roll,
                contactSpanFraction: contact.span,
                maxPlausibleHeightM: contact.maxHeightM,
                minHeightWidthRatio: contact.minRatio)
            let geoRaw: Double? = geoEst?.forwardM
            // 距離 NaN/inf/負值 fail-closed 視為無此來源
            // （nil→另一來源或距離未知 caution），不可
            // 進融合/min/max/平滑/歷史毒化後續幀。
            let geoDist = geoRaw.flatMap {
                $0.isFinite && $0 > 0
                    ? $0 * (det.superClass == .static ? 0.92 : 0.88)
                    : nil
            }
            var depthDist: Double?
            var rawDepthDist: Double?
            var depthAge: TimeInterval = 0
            if let depthMap, let depthGeo, let depthPose,
               !depthPoseGated {
                // 深度 z 先逐樣本換算水平距離，與 geoDist 同定義
                // 才可比較衝突/取平均（混用時近處系統性偏遠）。
                // 新介面 closure 為 (u, v)——參數順序不可寫反，
                // u 供 roll 補償的 ray mix、v 供俯角；姿態用
                // 深度圖擷取當下者（depthPose），不用當下幀
                // snap.tilt/roll（第3輪整合）。
                let rawDepth = depth.medianHorizontalDistance(
                    in: depthMap, bbox: det.bbox, now: now,
                    zToHorizontalFactor: { u, v in
                        depthGeo.depthZToHorizontalFactor(
                            v: v, tiltDeg: depthPose.tiltDeg,
                            uCenter: u, rollDeg: depthPose.rollDeg)
                    })
                // 圖齡補償：擷取後已步行 walk×age（圖齡上限
                // 1.2s、位移可達 ~1.68m），舊上限 0.35m/15%
                // 遠小於位移、系統性報遠（走近 1.0m 仍只扣
                // 0.35m）。改全額步速×圖齡保守扣減，只以
                // 距離 60% 封頂防外推穿過物體；關聯到 track
                // 後若歷史證明靜止/未接近，重算段會撤銷補償
                // （靜止棘輪防護保留在有證據時，見重算段），
                // 無歷史者維持全額、不假設靜止。
                if let rawDepth, rawDepth.isFinite, rawDepth > 0 {
                    rawDepthDist = rawDepth
                    depthAge = max(0, now - depthMap.captureT)
                    if !depthAge.isFinite { depthAge = 0 }
                    let comp = min(snap.walk * depthAge,
                                   rawDepth * 0.6)
                    depthDist = max(0.2, rawDepth - comp)
                }
            }
            var dist: Double?
            var src = ""
            switch (geoDist, depthDist) {
            case let (g?, d?):
                // 不取平均（P0-4）：未校準來源平均會稀釋較近值、
                // 延後 danger。一律偏近：min + 差距 15%。
                if abs(g - d) / max(g, d) > 0.4 {
                    dist = min(g, d); src = "幾何與深度不一致，取較近"
                } else {
                    dist = min(g, d) + abs(g - d) * 0.15
                    src = "幾何＋深度（偏近融合）"
                }
            case let (g?, nil): dist = g; src = "地面幾何"
            case let (nil, d?): dist = d; src = "深度模型"
            case (nil, nil): dist = nil; src = ""
            }
            // P0 #6 框底裁切：真實底邊在畫面外，真實距離 ≤ 盲區，
            // 不是等於盲區。融合值（深度中位數可能量到較遠的身體）
            // 一律壓到盲區為上限；tilt 偏直盲區 >1.2m 時舊版把裁切
            // 當盲區距離，純幾何永遠產不出 danger。
            // 框底裁切證據已在迴圈頭算好（供低信心無
            // 條件放行共用同一判定，不另算一份分歧）。
            let bottomClipped = bottomClippedEvidence
            // 裁切上限用框所在欄的盲區（roll 時左右欄不同，
            // 中央/最小盲區都會錯估該欄上限，第2輪A P1-18）。
            // 盲區 NaN/inf 視為算不出，退中央欄盲區，
            // 皆不可算時下方 cap 退 danger 半徑。
            let columnBlindM = geo.blindZoneM(
                tiltDeg: snap.tilt, rollDeg: snap.roll,
                uCenter: Double(det.bbox.midX))
                .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                ?? blindM
            // 融合結果非有限值（溢位/NaN 傳播）視為
            // 距離未知；裁切/貼臉者下方 cap 以盲區上限
            // 補上，不讓 min(NaN, cap)=NaN 穿透。
            if let d = dist, !d.isFinite || d <= 0 { dist = nil }
            // 框頂裁切（第5輪整合讀 clippedTop）：物體高出
            // 畫面上緣，高度不帶距離資訊，誠實標示來源；
            // 距離仍以框底/深度為準，不另造假值。
            if det.clippedTop {
                src = src.isEmpty ? "框頂裁切，高度未知"
                    : src + "；框頂裁切，高度未知"
            }
            if depthPoseGated, depthMap != nil {
                src = src.isEmpty ? "深度圖姿態差過大未套用，距離不確定"
                    : src + "；深度圖姿態差過大未套用，距離不確定"
            }
            if bottomClipped {
                // 盲區算不出時以 danger 半徑為上限
                // （比照 tooClose），不可保留融合遠值
                // 或距離未知讓裁切近物被當遠物。
                let cap = columnBlindM
                    ?? GroundGeometry.dangerDistM
                dist = min(dist ?? cap, cap)
                src = src.isEmpty ? "框底裁切，距離不超過盲區"
                    : src + "；框底裁切，距離不超過盲區"
            }
            // det.tooClose：框寬飽和整個畫面，物體貼臉、寬度不再帶
            // 距離資訊。距離只知在盲區內（盲區算不出時以 danger 半徑
            // 為上限），融合值一律壓到上限，等級下限在下方另行拉高；
            // 舊版不讀此旗標，貼臉障礙靠幾何假裝量得到距離。
            if det.tooClose {
                let cap = columnBlindM ?? GroundGeometry.dangerDistM
                dist = min(dist ?? cap, cap)
                src = src.isEmpty ? "物體貼近，距離不超過盲區"
                    : src + "；物體貼近，距離不超過盲區"
            }
            // 寬扁框把關（P0-5）：須有深度近物證據（深度距離
            // 不遠於幾何 25% 以上）或信心遠超進場門檻，否則
            // 視為地面紋理/陰影假框丟棄；貼臉框豁免。姿態
            // 閘門擋下深度時證據是「不可得」不是「無近物」，
            // 不可據此丟棄真障礙（轉頭時長椅/橫停機車被當
            // 地面紋理），退回幾何距離＋不確定標註保留。
            if wideFlat, !clippedNearEvidence {
                let depthConfirms = depthDist != nil
                    && depthDist! <= (geoDist ?? depthDist!) * 1.25
                let enterThreshold = Self.effectiveEnterThreshold(
                    det, hot: snap.hot)
                // 近距低信心寬扁框 provisional 放行（整合
                // 接線）：融合/幾何距離（取較近者）≤2m、信心
                // 在進場門檻−0.15 內（−0.151 容浮點邊界，
                // 與下方近距低信心進場同慣例）、且無深度
                // 確認時，舊版在此直接丟棄沉默——長椅/橫停
                // 機車已在 2m 內仍無 provisional、無聲震。
                // 改放行進候選，下方既有流程以 provisional
                // 發出（≤danger/裁切 immediate 建 track，
                // 其餘首幀 emitProvisional、次幀確認），
                // src 明示暫定不冒充已確認。遠距或信心低於
                // 門檻−0.15 維持丟棄，地面紋理假框不進場。
                let nearEvidenceM = [dist, geoDist]
                    .compactMap { $0 }.min()
                let nearLowConfidenceWideFlat = !depthConfirms
                    && det.score >= enterThreshold - 0.151
                    && (nearEvidenceM.map { $0 <= 2.0 } ?? false)
                if nearLowConfidenceWideFlat,
                   det.score < enterThreshold + 0.15 {
                    src = src.isEmpty
                        ? "寬扁近距低信心，暫定障礙確認中"
                        : src + "；寬扁近距低信心，暫定障礙確認中"
                }
                guard depthConfirms || depthPoseGated
                        || det.score >= enterThreshold + 0.15
                        || nearLowConfidenceWideFlat
                else {
                    // 寬扁近距低信心被丟棄（信心低於進場
                    // −0.15 或距離 2–2.5m）：標飽和擋綠/擋
                    // 方向，不沉默。
                    markSaturatedIfNearDiscard(det, nearM: nearEvidenceM)
                    continue
                }
            }
            // 區間精確度：距離含深度成分且該圖尺度未校準 → 顯示
            // 區間放寬；純幾何距離不因深度未校準被放寬（幾何未校準
            // 另由 degraded 呈現）。
            // 框底可能非接地：距離標不確定（src 明示＋顯示
            // 區間放寬），等級以保守下界判定擋綠（下方）。
            let possiblyNonGround = geoEst?.possiblyNonGround ?? false
            if possiblyNonGround {
                src = src.isEmpty
                    ? "框底可能被遮擋非接地，距離不確定"
                    : src + "；框底可能被遮擋非接地，距離不確定"
            }
            let rangeCalibrated = !possiblyNonGround
                && (depthDist == nil
                    || (depthMap?.scaleCalibrated ?? true))
            // lat/bearing 用 fail-closed 版（第5輪整合
            // lateralIfEvaluable/lateralFactor）：不可評估
            // 回 nil，不退回近似冒充中心；bearing 無法評估
            // 時記 0（走廊判定保守、方向由 lat nil 擋 stop）。
            // 橫向裁切時 lat 只是界，區間往裁切側延伸
            // （見 halfWidth/inCorridor 與 avoidDirection）。
            // lat/bearing 與距離同點（接觸點 u/vContact）：
            // 舊版距離取底邊角、lat 取 (midX, vBottom)，
            // roll 下是兩個不同地面點，方向跟著錯。融合
            // 距離與幾何距離不同時 lat 沿同一接觸射線等比
            // 縮放（lat/forward 恆定），不換取樣點。
            let bearing: Double = {
                if let geoEst, geoEst.forwardM > 0 {
                    return atan2(geoEst.latM, geoEst.forwardM)
                        * 180 / .pi
                }
                return geo.lateralFactor(
                    u: Double(det.bbox.midX),
                    v: Double(det.bbox.maxY),
                    tiltDeg: snap.tilt, rollDeg: snap.roll)
                    .map { atan($0) * 180 / .pi } ?? 0
            }()
            var lat: Double?
            if let dist {
                if let geoEst, geoEst.forwardM > 0,
                   geoEst.forwardM.isFinite {
                    lat = geoEst.latM * dist / geoEst.forwardM
                } else {
                    lat = geo.lateralIfEvaluable(
                        uCenter: Double(det.bbox.midX),
                        distanceM: dist,
                        v: Double(det.bbox.maxY),
                        tiltDeg: snap.tilt, rollDeg: snap.roll)
                }
            }
            // lat/bearing NaN fail-closed：lat 視為未知
            // （走廊判定退 bearing、方向擋 stop），
            // bearing 視為正前方 0（進走廊警告），
            // 不可讓 NaN 比較恆 false 把近物判走廊外。
            if let l = lat, !l.isFinite { lat = nil }
            let bearingFinite = bearing.isFinite ? bearing : 0
            // 等級不確定性折減不疊加（第2輪A P1-16）：幾何距離
            // 已含接觸折減（0.88/0.92）、融合已偏近（min+15%），
            // 再乘完整 0.85/0.78 是重複保守、danger 門檻被
            // 系統性提前。改定「總折減目標」再除以已施加量：
            // 純幾何總 0.85、融合含未校準深度總 0.78、深度-only
            // 未校準總 0.70（無先行折減）、含已校準深度總 0.88。
            let contactFactor = det.superClass == .static ? 0.92 : 0.88
            // 折減疊加精確化（第5輪P1）：已施加量以實算
            // dist/min(來源) 計，不用猜的 0.93；總折減
            // 目標不變。裁切/貼臉 dist 已是上限，總目標
            // 放寬到 0.95 避免與等級下限三重疊加假 danger
            // （下限本身已 fail-closed）。
            // 保守下界折減（P0）：純幾何時等級距離改以
            // conservativeForwardM 為準（非接地遮擋下界＋
            // roll 接觸模型不確定），ratio 乘進 levelFactor
            // 使 effDist = 保守下界×0.85。深度有值時融合已
            // 取較近者，不重複折減。裁切/貼臉已有上限＋
            // 等級下限，不再疊加。
            let conservativeRatio: Double = {
                guard depthDist == nil, !bottomClipped,
                      !det.tooClose, let geoEst,
                      geoEst.forwardM > 0 else { return 1.0 }
                return min(1.0, geoEst.conservativeForwardM
                           / geoEst.forwardM)
            }()
            let levelFactor: Double = {
                let clipped = bottomClipped || det.tooClose
                switch (geoDist != nil, depthDist != nil) {
                case (true, true):
                    let nearest = min(geoDist!, depthDist!)
                    let applied = nearest > 0.05
                        ? min(max((dist ?? nearest) / nearest, 0.7), 1.0)
                        : 0.93
                    let target = clipped ? 0.95
                        : (rangeCalibrated ? 0.88 : 0.78)
                    return target / applied
                case (true, false):
                    return (clipped ? 0.95 : 0.85)
                        / contactFactor * conservativeRatio
                case (false, true):
                    return clipped ? 0.95
                        : (rangeCalibrated ? 0.88 : 0.70)
                case (false, false):
                    return clipped ? 0.95 : 0.85
                }
            }()
            candidates.append(TrackCandidate(
                det: det, dist: dist, lat: lat,
                bearing: bearingFinite, src: src,
                bottomClipped: bottomClipped,
                rangeCalibrated: rangeCalibrated,
                // levelFactor NaN（保守下界比值損壞等）
                // fail-closed 用最保守折減 0.70，
                // 不可讓 effDist=NaN 洗掉等級。
                levelDistFactor: levelFactor.isFinite
                    ? min(max(levelFactor, 0.1), 1.0) : 0.70,
                geoDist: geoDist, rawDepthDist: rawDepthDist,
                depthAge: depthAge,
                possiblyNonGround: possiblyNonGround,
                contactV: geoEst?.vContact,
                contactSlopeDvDu: geoEst?.contactSlopeDvDu ?? 0))
        }

        // Track 保留窗（v24 pruneTracks）：已確認（hits≥2）
        // 保留 2.5 秒，遮擋重現繼承歷史而非冷啟動；未確認
        // 者只留 coasting 窗。保留 ≠ 顯示：coasting 發出仍
        // 以 coastSeconds 把關（下方迴圈），舊位置不冒充現況。
        tracks.removeAll {
            now - $0.lastSeen > ($0.hits >= 2
                ? TrackingConfig.retainSeconds
                : TrackingConfig.coastSeconds)
        }

        // IoU 關聯：同超類別、IoU ≥ 0.25，全域貪婪一對一（高 IoU 先配），
        // 一個 track 一幀只吃一個候選、一個候選只進一個 track。
        let iou: (CGRect, CGRect) -> Double = { a, b in
            let inter = a.intersection(b)
            guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
            let interArea = Double(inter.width * inter.height)
            let union = Double(a.width * a.height + b.width * b.height) - interArea
            return union > 0 ? interArea / union : 0
        }
        // IoU 尺寸/類別（第2輪A P1-15）：接近時框快速變大、
        // 類別在超類別間閃爍（人↔靜態）都會讓舊關聯斷軌、
        // 平滑/TTC 歷史遺失。預測含尺寸變化率；分數取 IoU 與
        // IoS（交集/較小框）折減後的大者，框內含關係也算關聯；
        // 跨超類別須強重疊或同 fineLabel 才准，防鄰近異物誤併。
        let ios: (CGRect, CGRect) -> Double = { a, b in
            let inter = a.intersection(b)
            guard !inter.isNull, inter.width > 0, inter.height > 0
            else { return 0 }
            let interArea = Double(inter.width * inter.height)
            let smaller = min(Double(a.width * a.height),
                              Double(b.width * b.height))
            return smaller > 0 ? interArea / smaller : 0
        }
        var pairs: [(iou: Double, track: Int, cand: Int)] = []
        for (ti, track) in tracks.enumerated() {
            // 運動預測（P1）：框中心速度＋尺寸變化率外推到本幀。
            // Kalman 預測框（中心+log尺寸常速外推，dt 封頂 0.5s
            // 在 filter 內）；無 filter 的舊 track 退回原框。
            let predicted = track.kalman?.predictedBox(at: now)
                ?? track.bbox
            for (ci, cand) in candidates.enumerated() {
                // Q6 TrackAssociationPolicy（provisional/
                // track 共用）：IoS 只准同 fine label＋
                // 面積比＋中心接近；同 superclass 異
                // fine 只看 IoU；跨類別不靠 containment
                // 搶 track。預測框為主、原框折減為輔。
                let predictedScore =
                    TrackAssociationPolicy.associationScore(
                        trackBox: predicted,
                        trackFineLabel: track.fineLabel,
                        trackSuperClass: track.superClass,
                        detection: cand.det)
                let rawScore =
                    TrackAssociationPolicy.associationScore(
                        trackBox: track.bbox,
                        trackFineLabel: track.fineLabel,
                        trackSuperClass: track.superClass,
                        detection: cand.det)
                let v = max(predictedScore ?? 0,
                            (rawScore ?? 0) * 0.9)
                if v >= TrackingConfig.iouThreshold {
                    pairs.append((v, ti, ci))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }
        var candTrack: [Int: Int] = [:]   // 候選索引 → track 索引
        var usedTracks = Set<Int>()
        for pair in pairs where candTrack[pair.cand] == nil
            && !usedTracks.contains(pair.track) {
            candTrack[pair.cand] = pair.track
            usedTracks.insert(pair.track)
        }

        // 先更新已關聯 track，再依信心高低處理未關聯者（新 track 進場）
        let order = candidates.indices.sorted { a, b in
            let aMatched = candTrack[a] != nil, bMatched = candTrack[b] != nil
            if aMatched != bMatched { return aMatched }
            return candidates[a].det.score > candidates[b].det.score
        }
        var emittedTrackIDs = Set<Int>()
        var emittedBoxes: [(superClass: SuperClass, bbox: CGRect)] = []
        for ci in order {
            var cand = candidates[ci]
            var track: ObstacleTrack
            if let ti = candTrack[ci] {
                track = tracks[ti]   // 續命：信心 ≥0.30 且 IoU 關聯到即可
            } else {
                // 新物體進場門檻單一來源在 Detection.enterThreshold
                // （車輛/行人讀熱更新快照、bicycle 固定例外）；
                // 舊版在此重寫一份，bicycle 被套車輛門檻，
                // 停放腳踏車永遠建不了 track。
                // 近距低信心進場（P0）：未過門檻者舊版在此直接丟棄，
                // 車 0.54／人 0.44 已在 1m 內仍無 provisional、無聲震，
                // 是完全沉默的假安全。距離證據（融合距離或框底幾何
                // 推估 geoDist，取較近者）≤2m、且信心只略低於門檻
                // （門檻−0.15 內，−0.001 容浮點邊界）者放行進下方
                // 既有流程，不另建機制：≤danger 距離/裁切/貼臉走
                // immediate 建 track，其餘首幀 emitProvisional（等級
                // 經 levelFor/coldLevel 取 max，≤2m 必 ≥caution，擋綠
                // 且 publish 近距 provisional 資格 1.8+步速≥2.4m 必
                // 含 2m，走廊內聲震、走廊外 sideTarget caution 聲震），
                // 次幀 pending 確認後建 track。遠距或信心低於
                // 門檻−0.15 維持原門檻丟棄，避免遠距誤報進場。
                // tooClose 且距離算不出（融合/幾何皆 nil、盲區亦
                // 不可算）時，框寬飽和本身即貼臉證據，同樣放行。
                let enterThreshold = Self.effectiveEnterThreshold(
                    cand.det, hot: snap.hot)
                let nearEvidenceM = [cand.dist, cand.geoDist]
                    .compactMap { $0 }.min()
                let nearLowConfidence =
                    cand.det.score >= enterThreshold - 0.151
                    && (nearEvidenceM.map { $0 <= 2.0 }
                        ?? cand.det.tooClose)
                // tooClose/bottomClipped 低信心無條件
                // 近距證據：信心多低、盲區上限多遠
                // （tilt 偏直 cap 可 >2m）都不丟棄，
                // 一律進下方 provisional 發出（首幀
                // emitProvisional、次幀 pending 確認
                // 才建 track，見 immediate 排除），
                // 不可只標飽和降級就讓貼臉/裁切近物
                // 不進障礙清單、無聲震。
                let lowConfidenceClipped =
                    (cand.det.tooClose || cand.bottomClipped)
                    && cand.det.score < enterThreshold
                guard cand.det.score >= enterThreshold
                        || nearLowConfidence
                        || lowConfidenceClipped else {
                    // 近距/tooClose 低信心未過進場且不在
                    // nearLowConfidence 放行窗：丟棄前標飽和，
                    // publish 降級擋綠＋方向 stop 明示，
                    // 不可近物在眼前卻綠燈/照給閃避方向。
                    markSaturatedIfNearDiscard(
                        cand.det, nearM: nearEvidenceM)
                    continue
                }
                // 進場時間累積（P0-13）：單幀高信心誤報不建 track
                // （建了還會 coasting 0.9 秒假警告）。須 2 幀確認，
                // 除非信心遠超門檻或已在 danger 距離（遲到更危險）。
                // provisional 發出（第5輪P0-1）：2 幀確認前
                // 新障礙也要進 all 擋車道/綠燈，不可不存在
                // 讓方向先承諾進它站的車道。近距走廊內由
                // publish 當警告目標（快速接近不等確認）。
                func emitProvisional(seenCount: Int = 1) {
                    let hw = 0.35 + (cand.dist ?? 3) * 0.12
                        + (cand.det.widthTruncated ? 0.4 : 0)
                    // 橫向裁切 lat 是界：區間往裁切側延伸
                    // 0.4m 再判走廊重疊（第5輪整合）。
                    let corr = cand.lat.map {
                        $0 - hw - (cand.det.clippedLeft ? 0.4 : 0) <= GroundGeometry.corridorHalfWidthM
                            && $0 + hw
                                + (cand.det.clippedRight ? 0.4 : 0) >= -GroundGeometry.corridorHalfWidthM
                    } ?? (abs(cand.bearing) <= 15)
                    var lvl = Self.levelFor(
                        dist: cand.dist.map { $0 * cand.levelDistFactor },
                        inCorridor: corr, ttc: nil, closing: 0, hot: snap.hot)
                    // 首見即 cold（無歷史）：以距離本身給
                    // provisional 等級（走廊內 ≤4.5m caution、
                    // 4.5–6.5m 依 growing/正前方/非靜態
                    // caution，v24 cold 分支），不等 track
                    // 成熟。與 levelFor 取 max，只升不降。
                    // publish 對 caution 以上 provisional
                    // 一律給聲震（遠距方向保守 stop，見
                    // publish），不可有等級卻沉默到近距；
                    // 次幀建 track 後即為正式警告目標。
                    lvl = max(lvl, Self.coldLevel(
                        dist: cand.dist, inCorridor: corr,
                        bearing: cand.bearing,
                        superClass: cand.det.superClass,
                        areaGrowth: 0, growing: false,
                        hot: snap.hot))
                    // 警告遲滯（觸發層）：連續未達 triggerFrames
                    // 且非豁免（danger/裁切/貼臉/極近）時等級壓
                    // clear——障礙仍進清單擋車道/擋綠，只延遲
                    // 聲震警告，不延遲存在。danger 永不被遲滯壓。
                    if seenCount < effectiveTriggerFrames,
                       lvl == .caution,
                       !cand.bottomClipped, !cand.det.tooClose,
                       cand.det.superClass != .vehicle,
                       (cand.dist ?? 99) > 3.5 {
                        lvl = .clear
                    }
                    if cand.bottomClipped || cand.det.tooClose {
                        // 走廊內 danger、走廊外至少 caution
                        // （比照 track 等級下限）：裁切/貼臉
                        // provisional 不可因 cap 距離較遠
                        // 在走廊外被壓成 clear 沉默。
                        lvl = corr ? .danger
                            : max(lvl, .caution)
                    }
                    result.append(Obstacle(
                        id: "provisional-\(ci)",
                        label: Self.label(of: cand.det.superClass),
                        superClass: cand.det.superClass,
                        dist: cand.dist, lat: cand.lat,
                        bearing: cand.bearing, level: lvl,
                        inCorridor: corr,
                        tooClose: cand.det.tooClose
                            || (cand.dist ?? 99) < 0.8,
                        depthUnknown: false,
                        // cold 距離只給粗桶，不給假精確區間。
                        distText: Self.fmtColdDist(
                            cand.dist,
                            tooClose: cand.det.tooClose),
                        distRangeText: Self.fmtColdDist(
                            cand.dist, tooClose: cand.det.tooClose),
                        ttcText: "", srcText: "新障礙確認中",
                        halfWidth: hw,
                        widthM: cand.dist.flatMap { d in geo.lateralIfEvaluable(uCenter: Double(cand.det.bbox.maxX), distanceM: d, v: cand.contactV ?? Double(cand.det.bbox.maxY), tiltDeg: snap.tilt, rollDeg: snap.roll).flatMap { r in geo.lateralIfEvaluable(uCenter: Double(cand.det.bbox.minX), distanceM: d, v: cand.contactV ?? Double(cand.det.bbox.maxY), tiltDeg: snap.tilt, rollDeg: snap.roll).map { l in min(max(abs(r-l),0.05),12.0) } } },
                        ttc: cand.dist.map { $0 / max(snap.walk, 0.6) },
                        ttcIsMeasured: false,
                        widthTruncated: cand.det.widthTruncated,
                        provisional: true,
                        distIsUpperBound: cand.bottomClipped
                            || cand.det.tooClose,
                        latUncertainty: 0.15
                            + (cand.dist ?? 3)
                            * (snap.geometryCalibrated ? 0.06 : 0.16),
                        clippedLeft: cand.det.clippedLeft,
                        clippedRight: cand.det.clippedRight))
                    emittedBoxes.append(
                        (cand.det.superClass, cand.det.bbox))
                }
                // cold 材料種子：pending 確認進場者繼承首見
                // 時刻/面積與已確認幀數，立即進場者自本幀起算。
                var seedHits = 1
                var seedFirstSeen = now
                var seedFirstArea = Double(cand.det.bbox.width
                                           * cand.det.bbox.height)
                // 低信心 clipped 只進 provisional：
                // 不因裁切/貼臉/danger 距離 immediate
                // 建 track（單幀低信心誤報不可 coasting
                // 0.9 秒），須次幀 pending 確認；但首幀
                // provisional 已擋車道/綠燈並給聲震。
                let immediate = !lowConfidenceClipped
                    && (cand.det.score >= Self.effectiveEnterThreshold(cand.det, hot: snap.hot) + 0.15
                    || (cand.dist ?? 99) <= GroundGeometry.dangerDistM
                    || cand.bottomClipped || cand.det.tooClose)
                // 與本幀已發出框重疊者是同一物重複偵測，不進
                // pending 灌計數（第2輪A P1-10）。
                guard !emittedBoxes.contains(where: {
                    iou($0.bbox, cand.det.bbox) >= 0.5
                }) else {
                    // 重複框抑制：已發出者若為 clear 且本框
                    // 近距/tooClose，仍標飽和擋綠/擋方向。
                    markSaturatedIfNearDiscard(
                        cand.det, nearM: nearEvidenceM)
                    continue
                }
                if !immediate {
                    pendingEntries.removeAll { now - $0.t > 0.6 }
                    // 確認關聯容忍橫移/快速接近：只看 IoU≥0.25
                    // 時，橫移約一個框寬或接近使框快速放大/
                    // 中心外移即重置確認，4m cold caution 一直
                    // 停在 provisional。同超類別且尺寸比合理
                    // 時，改以中心位移橢圓門檻配對：容忍隨
                    // dt（橫移速度）與面積成長（接近速度
                    // 代理）放大；真 IoU 配對分數較高優先，
                    // 多個 pending 取最佳者，不先到先搶。
                    let candArea = Double(cand.det.bbox.width
                                          * cand.det.bbox.height)
                    func pendingScore(
                        _ p: (superClass: SuperClass, bbox: CGRect,
                              count: Int, t: TimeInterval,
                              firstT: TimeInterval,
                              firstArea: Double,
                              confirmation:
                                DistinctCaptureConfirmation))
                            -> Double? {
                        let v = iou(p.bbox, cand.det.bbox)
                        if v >= 0.45
                            || (p.superClass == cand.det.superClass
                                && v >= 0.25) { return v }
                        guard p.superClass == cand.det.superClass
                        else { return nil }
                        let pArea = Double(p.bbox.width
                                           * p.bbox.height)
                        guard pArea > 0, candArea > 0 else {
                            return nil
                        }
                        let scale = sqrt(candArea / pArea)
                        guard scale >= 0.55, scale <= 3.0 else {
                            return nil
                        }
                        let dt = min(max(now - p.t, 0), 0.6)
                        let growthTol = min(
                            0.06, max(0, scale - 1) * 0.25)
                        let tolX = min(0.22, max(
                            0.11, 0.95 * Double(max(
                                p.bbox.width,
                                cand.det.bbox.width)))
                            + 0.18 * dt + growthTol)
                        let tolY = min(0.26, max(
                            0.12, 0.65 * Double(max(
                                p.bbox.height,
                                cand.det.bbox.height)))
                            + 0.18 * dt + growthTol)
                        let dx = Double(cand.det.bbox.midX
                                        - p.bbox.midX)
                        let dy = Double(cand.det.bbox.midY
                                        - p.bbox.midY)
                        let norm = (dx / tolX) * (dx / tolX)
                            + (dy / tolY) * (dy / tolY)
                        guard norm <= 1 else { return nil }
                        return 0.25 - 0.1 * norm
                    }
                    let matchIdx = pendingEntries.indices
                        .compactMap { i in
                            pendingScore(pendingEntries[i])
                                .map { (i, $0) }
                        }
                        .max { $0.1 < $1.1 }?.0
                    if let idx = matchIdx {
                        // 同幀灌水防護（P1-10）：同一幀的第二個
                        // 重疊候選不可把「2 幀確認」灌成 1 幀。
                        // pending 的 t 與本幀 now 相同即同幀計過。
                        guard pendingEntries[idx].t < now else {
                            markSaturatedIfNearDiscard(
                                cand.det, nearM: nearEvidenceM)
                            continue
                        }
                        // Q6 confirmation 只認 distinct
                        // captureT：同圖重送不灌計數，
                        // generation 切換重置。
                        guard pendingEntries[idx].confirmation
                            .register(
                                captureT: captureNow,
                                generation:
                                    detectedBatch.generation)
                        else {
                            emitProvisional(
                                seenCount:
                                    pendingEntries[idx].count)
                            continue
                        }
                        pendingEntries[idx].count =
                            pendingEntries[idx].confirmation.count
                        pendingEntries[idx].bbox = cand.det.bbox
                        pendingEntries[idx].t = now
                        // 連續 triggerFrames 幀確認才建 track
                        // （警告遲滯觸發層，預設 3）；此前每幀
                        // provisional 進清單擋車道/擋綠。
                        // 低信心裁切/貼臉維持 2 幀建 track
                        // （danger 鄰域須有 coast 保護，不等 3 幀）。
                        guard pendingEntries[idx].count
                                >= (lowConfidenceClipped
                                    ? min(2, effectiveTriggerFrames)
                                    : effectiveTriggerFrames) else {
                            emitProvisional(
                                seenCount: pendingEntries[idx].count)
                            continue
                        }
                        seedHits = pendingEntries[idx].count
                        seedFirstSeen = pendingEntries[idx].firstT
                        seedFirstArea = pendingEntries[idx].firstArea
                        pendingEntries.remove(at: idx)
                    } else {
                        var confirmation =
                            DistinctCaptureConfirmation()
                        confirmation.register(
                            captureT: captureNow,
                            generation: detectedBatch.generation)
                        pendingEntries.append((
                            cand.det.superClass, cand.det.bbox, 1,
                            now, now,
                            Double(cand.det.bbox.width
                                   * cand.det.bbox.height),
                            confirmation))
                        emitProvisional()
                        continue
                    }
                }
                // maxTracks 飽和以急迫度淘汰（第2輪A P1-14）：
                // 只比距離會淘汰遠處快速接近的車、保留近處走廊
                // 外靜物。急迫度 = 等級＋走廊＋實測 TTC＋距離。
                if tracks.count >= TrackingConfig.maxTracks {
                    func urgency(level: WarningLevel, dist: Double?,
                                 corridor: Bool, ttc: Double?,
                                 measured: Bool) -> Double {
                        var s = Double(level.rawValue) * 100
                            - min(dist ?? 10, 10) * 5
                            + (corridor ? 20 : 0)
                        if measured, let ttc {
                            s += max(0, 30 - ttc * 10)
                        }
                        return s
                    }
                    let candHalfWidth: Double = 0.35
                        + (cand.dist ?? 3) * 0.12
                        + (cand.det.widthTruncated ? 0.4 : 0.0)
                    let candCorridor: Bool = cand.lat.map {
                        abs($0) <= GroundGeometry.corridorHalfWidthM
                            + candHalfWidth
                    } ?? (abs(cand.bearing) <= 15)
                    let candLevel = Self.levelFor(
                        dist: cand.dist.map { $0 * cand.levelDistFactor },
                        inCorridor: candCorridor, ttc: nil, closing: 0, hot: snap.hot)
                    let candScore = urgency(
                        level: candLevel, dist: cand.dist,
                        corridor: candCorridor, ttc: nil, measured: false)
                    // 保留窗內的陳舊 track（>coastSeconds 未見）
                    // 優先淘汰，不佔名額擋新目標進場。
                    let unemitted = tracks.indices.filter {
                        !emittedTrackIDs.contains(tracks[$0].id)
                    }
                    let stalePool = unemitted.filter {
                        now - tracks[$0].lastSeen
                            > TrackingConfig.coastSeconds
                    }
                    // 32 軌全已發出時 unemitted 為空，舊版 victim
                    // 為 nil、新近距 danger 直接被拒且不發出
                    // （無 warnTarget/聲震/車道阻擋，P0）。
                    // 已發出者若等級嚴格低於新候選，仍可淘汰
                    // 其 track（本幀已發出的 obstacle 不撤回，
                    // 只讓出名額給更急迫的新目標）；同級以上
                    // 不淘汰，改走下方 provisional 發出。
                    let emittedLowPool = tracks.indices.filter {
                        emittedTrackIDs.contains(tracks[$0].id)
                            && (tracks[$0].lastObstacle?.level
                                ?? .clear) < candLevel
                    }
                    let victimPool = !stalePool.isEmpty ? stalePool
                        : !unemitted.isEmpty ? unemitted
                        : emittedLowPool
                    let victim = victimPool
                        .min { a, b in
                            let oa = tracks[a].lastObstacle
                            let ob = tracks[b].lastObstacle
                            return urgency(
                                level: oa?.level ?? .clear,
                                dist: tracks[a].smoothedDist,
                                corridor: oa?.inCorridor ?? false,
                                ttc: oa?.ttc,
                                measured: oa?.ttcIsMeasured ?? false)
                                < urgency(
                                level: ob?.level ?? .clear,
                                dist: tracks[b].smoothedDist,
                                corridor: ob?.inCorridor ?? false,
                                ttc: ob?.ttc,
                                measured: ob?.ttcIsMeasured ?? false)
                        }
                    // 淘汰失敗（無可淘汰者/急迫度未勝出）不可
                    // 沉默丟棄已確認的新候選：標飽和降級＋擋
                    // 方向，且 caution 以上/貼臉/底邊裁切者以
                    // provisional 發出擋綠燈與車道；近距 danger
                    // （dist ≤ dangerDistM 或 tooClose）符合
                    // publish 的 provisional 警告資格，進
                    // warnTarget 觸發聲震。次幀重偵測到仍會
                    // 再次 provisional 或淘汰成功建 track，
                    // 不因無 track 而整段消失（僅單幀閃爍且
                    // 次幀漏檢時無 coasting，屬殘留）。
                    func rejectSaturated() {
                        obstacleSaturated = true
                        if candLevel >= .caution
                            || cand.det.tooClose
                            || cand.bottomClipped {
                            emitProvisional(
                                seenCount: effectiveTriggerFrames)
                        }
                    }
                    if let victim {
                        let vo = tracks[victim].lastObstacle
                        let victimScore = urgency(
                            level: vo?.level ?? .clear,
                            dist: tracks[victim].smoothedDist,
                            corridor: vo?.inCorridor ?? false,
                            ttc: vo?.ttc,
                            measured: vo?.ttcIsMeasured ?? false)
                        guard candScore > victimScore + 5 else {
                            rejectSaturated(); continue
                        }
                        tracks.remove(at: victim)
                        // 已犧牲一軌換名額＝清單不完整，仍標
                        // 飽和降級＋擋方向，不假裝場景完整。
                        obstacleSaturated = true
                        // candTrack 索引重映射（移除點之後遞減），
                        // 不整批丟棄關聯。
                        candTrack = candTrack
                            .filter { $0.value != victim }
                            .mapValues { $0 > victim ? $0 - 1 : $0 }
                    } else {
                        rejectSaturated(); continue
                    }
                }
                track = ObstacleTrack(id: nextTrackID, superClass: cand.det.superClass,
                                      fineLabel: cand.det.fineLabel,
                                      bbox: cand.det.bbox, smoothedDist: nil,
                                      smoothedLat: nil, bearing: cand.bearing,
                                      lastSeen: now, lastObstacle: nil,
                                      hits: seedHits,
                                      firstSeen: seedFirstSeen,
                                      firstArea: seedFirstArea)
                nextTrackID += 1
                // pending 已連續見 seedHits-1 幀（本幀在下方
                // observeSeen 補滿），遲滯計數繼承不重來。
                if seedHits > 1 {
                    for _ in 1..<seedHits {
                        track.hysteresis.observeSeen(
                            triggerFrames: effectiveTriggerFrames,
                            immediate: false)
                    }
                }
            }

            // 圖齡補償依運動證據重算：預設全額步速×圖齡
            // （無歷史的新 track 亦同，不假設靜止——舊半額
            // ＋0.35m 上限遠小於圖齡位移、系統性報遠）。
            // 歷史顯示接近中速率至少步速（實測可更高，封頂
            // 步速+1.5）；只有歷史證明未接近（≥0.3s 窗斜率
            // ≤0.1m/s）才撤銷補償，防站著不動逐幀棘輪進
            // danger。補償以距離 60% 封頂，不外推穿物。
            if let rawDepth = cand.rawDepthDist {
                var compRate = snap.walk
                if candTrack[ci] != nil,
                   let prevDist = track.smoothedDist,
                   let anchor = track.distHistory
                       .filter({ now - $0.t >= 0.3 })
                       .min(by: { abs(now - $0.t - 0.45)
                                < abs(now - $1.t - 0.45) }) {
                    let observed = (anchor.dist - prevDist)
                        / max(now - anchor.t, 0.01)
                    if observed > 0.3 {
                        compRate = min(max(observed, snap.walk),
                                       snap.walk + 1.5)
                    } else if observed <= 0.1 {
                        compRate = 0
                    }
                }
                let comp = min(compRate * cand.depthAge,
                               rawDepth * 0.6)
                let depthNow = max(0.2, rawDepth - comp)
                switch (cand.geoDist, depthNow) {
                case let (g?, d):
                    cand.dist = abs(g - d) / max(g, d) > 0.4
                        ? min(g, d)
                        : min(g, d) + abs(g - d) * 0.15
                case (nil, let d):
                    cand.dist = d
                }
                if cand.bottomClipped || cand.det.tooClose {
                    let cap = geo.blindZoneM(
                        tiltDeg: snap.tilt, rollDeg: snap.roll,
                        uCenter: Double(cand.det.bbox.midX))
                        ?? blindM ?? GroundGeometry.dangerDistM
                    cand.dist = min(cand.dist ?? cap, cap)
                }
                if let d = cand.dist {
                    cand.lat = geo.lateralIfEvaluable(
                        uCenter: Double(cand.det.bbox.midX),
                        distanceM: d, v: Double(cand.det.bbox.maxY),
                        tiltDeg: snap.tilt, rollDeg: snap.roll)
                }
            }

            // per-track 平滑：EMA＋跳變限幅，只跟自己的歷史比。
            // dt 正規化：alpha 與限幅都隨幀間隔縮放，fps 變化（過熱
            // 降載/推論變慢）不改變平滑的時間常數；舊版固定 alpha＋
            // 固定 0.5m 限幅，fps 越低平滑越鈍、限幅相對越嚴。
            // 不對稱限幅（fail-closed）：接近方向放寬（步行＋對向
            // 行人，漏掉接近比誤報危險），遠離方向收緊（距離突然
            // 跳遠多半是量測跳變，不可一幀就解除警告）。
            var dist = cand.dist
            var lat = cand.lat
            var bearing = cand.bearing
            let trackDt = candTrack[ci] != nil ? now - track.lastSeen : 0
            let alpha = trackDt > 0
                ? min(0.8, max(0.15, 1 - exp(-trackDt / 0.22))) : 1.0
            if candTrack[ci] != nil {
                bearing = track.bearing * (1 - alpha) + cand.bearing * alpha
            }
            var ttcText = ""
            var ttc: Double?          // TTC（進等級判定）：實測優先，
                                      // 新 track 首幀可為 provisional 先驗
            var ttcIsMeasured = false // 先驗 TTC 不可冒充實測（排序/urgent）
            var closingRate = 0.0
            if let d = cand.dist, let l = cand.lat {
                // 快速接近分級封頂（P0 雙重封頂修復）：舊版平滑
                // 即時上限 walk+1.2、closing 上限 walk+2.5，8m/s
                // 車在 10m 處真 TTC 1.25s、系統約 2.6–3.2s 只給
                // caution，danger 遲到至約 7m 內（低 fps 更晚）。
                // 改以原始距離逐幀 closing 的最近 3 樣本中位數
                // ＋連續 2 幀確認放寬：中位數 >walk+2.5（任一
                // 類別）或車輛類別中位數 >walk+1.2，且最近 2 幀
                // 皆持續接近，才把封頂放寬至
                // min(walk+12, max(walk+2.5, 中位數×1.25+0.5))
                // （8m/s 車 → walk+8 以上，TTC 回到真實值）。
                // 噪聲防護：單幀跳近只有 1 個大樣本，中位數與
                // 連續幀條件皆不過、不放寬；跳近後反彈的負樣本
                // 使連續條件立即失效；cap 隨中位數縮放，假確認
                // 也造不出遠超實測的 closing。間隔 >0.5s 樣本作廢。
                if let lastRaw = track.lastRawDist {
                    let rawDt = now - track.lastRawT
                    if rawDt > 0.5 {
                        track.rawClosingSamples.removeAll()
                    } else if rawDt >= 0.01 {
                        track.rawClosingSamples.append(
                            (lastRaw - d) / rawDt)
                        if track.rawClosingSamples.count > 5 {
                            track.rawClosingSamples.removeFirst(
                                track.rawClosingSamples.count - 5)
                        }
                    }
                }
                track.lastRawDist = d
                track.lastRawT = now
                // 距離移動平均入窗（框內深度前景中位數融合後）；
                // 接近方向下方走快速通道繞過 MA，遠離方向用 MA。
                let distMAValue = track.distMA.push(d)
                let recentRaw = Array(track.rawClosingSamples.suffix(3))
                let rawMedian: Double? = recentRaw.count >= 2
                    ? (recentRaw.count == 2
                        ? (recentRaw[0] + recentRaw[1]) / 2
                        : recentRaw.sorted()[1]) : nil
                let sustainedFast = rawMedian.map {
                    $0 > snap.walk + 2.5
                        && track.rawClosingSamples.suffix(2)
                            .allSatisfy { $0 > snap.walk + 1.2 }
                } ?? false
                let vehicleFast = cand.det.superClass == .vehicle
                    && (rawMedian.map {
                        $0 > snap.walk + 1.2
                            && track.rawClosingSamples.suffix(2)
                                .allSatisfy { $0 > snap.walk + 0.6 }
                    } ?? false)
                let closingCap = (sustainedFast || vehicleFast)
                    ? min(snap.walk + 12,
                          max(snap.walk + 2.5,
                              (rawMedian ?? 0) * 1.25 + 0.5))
                    : snap.walk + 2.5
                if let prevDist = track.smoothedDist, let prevLat = track.smoothedLat,
                   let lastT = track.distHistory.last?.t, now - lastT < 1.5 {
                    let dt = max(now - lastT, 0.01)
                    // P0-1：接近方向不經 EMA（EMA+限幅有效封頂低於
                    // 步速、danger 系統性遲到）。只以物理上限
                    // （步速+對向 2.5m/s）限幅後直接採用；
                    // 遠離方向才 EMA+緊限幅，防量測跳遠解除警告。
                    if d < prevDist {
                        // 接近噪聲棘輪防護（第2輪A P1-11）：舊版
                        // 接近方向全額採信（上限 (步速+2.5)·dt
                        // 遠大於步行位移），單幀向下噪聲被鎖進
                        // 平滑值、遠離又 EMA 慢回，距離棘輪壓近。
                        // 改：即時採信至 (步速+1.2)·dt+0.03（仍
                        // 高於步行接近速率，不遲到 danger）；
                        // 超出部分存 pendingNear，下一幀原始值
                        // 仍在該水準才確認採信（真快速接近兩幀
                        // 內追上，單幀噪聲不入帳）。已確認快速
                        // 接近（sustainedFast/vehicleFast）時即時
                        // 上限改 closingCap·dt，平滑距離不再逐幀
                        // 落後真距離、斜率不再被封頂壓低。
                        let instantLimit = ((sustainedFast || vehicleFast)
                            ? closingCap : snap.walk + 1.2) * dt + 0.03
                        // 確認條件：原始值仍在跳近水準或更近
                        // （快速接近時每幀再跳近，不可用 |差| 小
                        // 當條件，否則永遠確認不了、距離系統性
                        // 落後）；反彈回 pending 之上才算噪聲。
                        if let pending = track.pendingNearDist,
                           now - track.pendingNearT <= 0.35,
                           d <= pending + max(0.18, pending * 0.12) {
                            // 確認後物理上限用分級 closingCap
                            // （未確認時即 walk+2.5，同舊版）。
                            let physical = closingCap * dt * 2 + 0.05
                            dist = max(d, prevDist - physical)
                            track.pendingNearDist = nil
                        } else if prevDist - d > instantLimit {
                            dist = prevDist - instantLimit
                            track.pendingNearDist = d
                            track.pendingNearT = now
                        } else {
                            dist = d
                            track.pendingNearDist = nil
                        }
                        lat = prevLat * (1 - max(alpha, 0.5))
                            + l * max(alpha, 0.5)
                    } else {
                        track.pendingNearDist = nil
                        let upLimit = max(0.15, 1.2 * dt)
                        // 遠離方向移動平均（取代 EMA）：MA 仍含
                        // 近期近值，單幀跳遠被窗平均壓住；不低於
                        // prevDist（不假裝接近）、不超物理上行限幅。
                        dist = max(prevDist,
                                   min(distMAValue, prevDist + upLimit))
                        lat = prevLat * (1 - alpha) + l * alpha
                    }
                }
                track.smoothedDist = dist
                track.smoothedLat = lat
                track.distHistory.append((t: now, dist: dist!))
                // hist 保留 1.6 秒（v24）：遮擋短暫重現時
                // 跨度證據不因 1.0 秒窗被砍成冷啟動。
                track.distHistory.removeAll { now - $0.t > 1.6 }
                // 接近速率以約 0.45 秒窗的距離斜率計（取窗長最接近
                // 0.45s 且 ≥0.3s 的歷史點，dt 正規化除以實際窗長）：
                // 窗太短單幀跳變被放大成假 TTC，窗太長（舊版取最舊
                // 1 秒點）加速接近被稀釋。新 track 尚無 ≥0.3s 主窗時
                // 改用 ≥0.12s 早窗（位移/速率門檻更嚴）盡早給實測
                // TTC，不等滿 0.3s 沉默（快速接近 0.3s 已逼近 ~2m）；
                // 連早窗都沒有（首幀起 ~0.12s）給 provisional 先驗
                // TTC（見下），實測窗一到即被實測取代或清除。
                let primaryAnchor = track.distHistory
                    .filter { now - $0.t >= 0.3 }
                    .min { abs(now - $0.t - 0.45) < abs(now - $1.t - 0.45) }
                let earlyAnchor = primaryAnchor == nil
                    ? track.distHistory
                        .filter { now - $0.t >= 0.12 }
                        .min { $0.t < $1.t }
                    : nil
                if let anchor = primaryAnchor ?? earlyAnchor,
                   let dNow = dist {
                    let isEarly = primaryAnchor == nil
                    let measured = (anchor.dist - dNow) / (now - anchor.t)
                    // 假 TTC 防護（第5輪P1）：總位移須超過噪聲地板
                    // （早窗更嚴，防短窗放大單幀跳變），否則單幀
                    // 跳近被放大成假倒數/假 danger。速率超上限
                    // 不再整段丟棄——舊版丟棄使 5m/s 車在 6m 處
                    // 無 TTC 沉默、到 2.9m 才 caution；改封頂至
                    // 分級上限 closingCap（未確認快速接近時
                    // walk+2.5、已確認時隨實測中位數放寬，見
                    // 上方平滑段）：快速接近得到接近真實的 TTC，
                    // danger 門檻（1.8s）不再系統性遲到。
                    let drop = anchor.dist - dNow
                    if measured > (isEarly ? 0.6 : 0.3),
                       drop > (isEarly ? max(0.22, dNow * 0.07)
                                       : max(0.12, dNow * 0.05)) {
                        // walkSpeed 先驗：平滑滯後使實測斜率系統性
                        // 低估接近速率；已確認在接近時，接近速率
                        // 至少以 0.6×步行速度計（靜止障礙的真實
                        // 接近速率就是步行速度）。靜止/遠離
                        // （measured ≤門檻）不套先驗，不假接近。
                        closingRate = min(max(measured, 0.6 * snap.walk),
                                          closingCap)
                        ttc = dNow / closingRate
                        ttcIsMeasured = true
                        if let ttc, ttc <= 6 {
                            ttcText = "約\(max(1, Int(ceil(ttc))))秒內"
                        }
                    }
                } else if let dNow = dist,
                          abs(l) <= GroundGeometry.corridorHalfWidthM
                              + (track.lastObstacle?.halfWidth ?? 0.35) {
                    // provisional 先驗 TTC：無任何歷史窗可實測時，
                    // 走廊附近先以步速接近計（靜止障礙的真實接近
                    // 速率），封底 danger 門檻——先驗只到 caution，
                    // 不憑先驗造 danger、不顯示倒數、不冒充實測
                    // （ttcIsMeasured=false、closingRate 不入帳，
                    // coasting 不會拿先驗當實測速率）。~0.12s 後
                    // 早窗實測接手：真接近升級、未接近即清除。
                    ttc = max(dNow / max(snap.walk, 0.6),
                              snap.hot.dangerTtcSeconds)
                }
            }
            // P0 #6：平滑不可把裁切/貼臉框拉回盲區外。EMA 跟著較遠的歷史
            // 時 dist 會 > 盲區、danger 被平滑吞掉；壓回上限並同步
            // track 平滑值/歷史末點，下一幀不從舊遠值再拉一次。
            // 橫向以壓後距離重算，避免舊 lat 把走廊內誤判成走廊外。
            if cand.bottomClipped || cand.det.tooClose {
                let cap = geo.blindZoneM(
                    tiltDeg: snap.tilt, rollDeg: snap.roll,
                    uCenter: Double(cand.det.bbox.midX))
                    ?? blindM ?? GroundGeometry.dangerDistM
                dist = min(dist ?? cap, cap)
                if let d = dist {
                    // lat 須含 v/tilt/roll（第2輪A P0-6）：舊版
                    // 只傳 u 與距離，退回中央列線性近似，roll
                    // 時裁切框橫向系統性偏，走廊判定跟著錯。
                    lat = geo.lateralIfEvaluable(
                        uCenter: Double(cand.det.bbox.midX),
                        distanceM: d,
                        v: Double(cand.det.bbox.maxY),
                        tiltDeg: snap.tilt, rollDeg: snap.roll)
                    track.smoothedDist = d
                    track.smoothedLat = lat
                    if track.distHistory.last?.t == now {
                        track.distHistory[track.distHistory.count - 1] =
                            (t: now, dist: d)
                    }
                }
            }
            // dist 未知時保留 track 既有平滑值供下幀用，本幀誠實報未知
            // Kalman 更新：predict 到本幀再融合量測框；
            // velX/velY/scaleRate 鏡像 filter 速度供 cold 判定。
            if var kf = track.kalman {
                kf.update(bbox: cand.det.bbox, t: now)
                track.kalman = kf
            } else {
                track.kalman = BoxKalmanFilter(
                    bbox: cand.det.bbox, t: now)
            }
            if let kf = track.kalman {
                track.velX = kf.velX
                track.velY = kf.velY
                track.scaleRate = kf.scaleRate
            }
            // 跨超類別關聯（P1-15）後類別跟隨最新偵測，標籤誠實。
            track.superClass = cand.det.superClass
            track.fineLabel = cand.det.fineLabel
            track.lastClosingRate = closingRate
            track.lastLevelFactor = cand.levelDistFactor
            track.lastRangeCalibrated = cand.rangeCalibrated
            // track.bbox 存 Kalman 濾波框（抖動平滑後），
            // 關聯/IoS 以此為準；量測框只進 filter。
            track.bbox = track.kalman?.box ?? cand.det.bbox
            track.bearing = bearing
            track.lastSeen = now
            track.lastYawDeg = snap.yaw
            if candTrack[ci] != nil { track.hits += 1 }

            // 半寬：框左右緣在該距離的橫向跨度一半。走廊判定看
            // 區間重疊（|lat| ≤ 0.3＋halfWidth），不只看中心點：
            // 寬車中心在走廊外、車身已侵入走廊時舊判定漏掉。
            // 距離未知時給保守半寬，方向仍以 bearing 判。
            // 框貼左右緣 = 寬度被畫面截斷，旗標貫穿到
            // Obstacle/avoidDirection（第3輪整合）。
            // 寬度截斷讀 Detector 旗標（第5輪整合），
            // 不再以 bbox 貼邊推估。
            let widthTruncated = cand.det.widthTruncated
            let halfWidth: Double
            var measuredSpan: Double? = nil
            if let dist {
                // 框緣 lat 用 fail-closed 版；任一緣不可評估
                // 時跨度以保守值計，不退近似。
                // 框緣 lat 沿 roll 接觸線取樣（與距離同源）：
                // v(u) = contactV + slope·(u−midX)，夾回畫面；
                // 舊版兩緣同用 vBottom，roll 下一緣是空角、
                // 跨度系統性扭曲。無接觸估計時退回 vBottom。
                func edgeV(_ u: Double) -> Double {
                    guard let cv = cand.contactV else {
                        return Double(cand.det.bbox.maxY)
                    }
                    return min(max(cv + cand.contactSlopeDvDu
                        * (u - Double(cand.det.bbox.midX)), 0), 1)
                }
                let latR = geo.lateralIfEvaluable(
                    uCenter: Double(cand.det.bbox.maxX),
                    distanceM: dist,
                    v: edgeV(Double(cand.det.bbox.maxX)),
                    tiltDeg: snap.tilt, rollDeg: snap.roll)
                let latL = geo.lateralIfEvaluable(
                    uCenter: Double(cand.det.bbox.minX),
                    distanceM: dist,
                    v: edgeV(Double(cand.det.bbox.minX)),
                    tiltDeg: snap.tilt, rollDeg: snap.roll)
                let span = (latR != nil && latL != nil)
                    ? abs(latR! - latL!) : 1.2
                measuredSpan = (latR != nil && latL != nil) ? span : nil
                // 半寬吸收不確定性（第5輪整合 expandedHalfWidthM
                // ＋既有距離比例項取大，不縮小既有保守量）：
                // expanded 含校準/FOV 相對誤差；舊式含未校準
                // 14%+0.1m。兩者取大避免接新 API 反而變窄。
                let baseHalf = max(span / 2, 0.15)
                    + (widthTruncated ? 0.4 : 0)
                let expanded = geo.expandedHalfWidthM(
                    halfWidthM: baseHalf, atForwardM: dist)
                    ?? baseHalf * 1.25
                let legacy = baseHalf
                    + dist * (snap.geometryCalibrated ? 0.05 : 0.14)
                    + (snap.geometryCalibrated ? 0 : 0.1)
                halfWidth = min(max(expanded, legacy), 6.0)
            } else {
                halfWidth = 0.6
            }
            // 走廊判定：既有區間重疊 ∪ latInterval（含 yaw/
            // 比例不確定性）重疊 ∪ 裁切側延伸，只放寬不收窄。
            let inCorridor: Bool = {
                guard let lat else { return abs(bearing) <= 15 }
                let lo = lat - halfWidth
                    - (cand.det.clippedLeft ? 0.4 : 0)
                let hi = lat + halfWidth
                    + (cand.det.clippedRight ? 0.4 : 0)
                if lo <= GroundGeometry.corridorHalfWidthM && hi >= -GroundGeometry.corridorHalfWidthM { return true }
                if let dist,
                   let interval = geo.latInterval(
                       latM: lat, halfWidthM: halfWidth,
                       atForwardM: dist) {
                    return interval.left <= GroundGeometry.corridorHalfWidthM
                        && interval.right >= -GroundGeometry.corridorHalfWidthM
                }
                return false
            }()
            let tooClose = cand.det.tooClose || (dist ?? 99) < 0.8
            let conflict = cand.src.hasPrefix("幾何與深度不一致")
            var level = Self.levelFor(
                dist: dist.map { $0 * cand.levelDistFactor },
                inCorridor: inCorridor, ttc: ttc, closing: closingRate, hot: snap.hot)
            // 冷啟動分支（v24 gradeObstacle cold）：hits<3
            // 或 hist<4 或跨度<350ms 時 closing/TTC 尚不可信，
            // 新出現/遮擋重現目標在 2.5–6.5m 不可因無實測
            // closing 而不警告——以距離本身＋面積成長給
            // provisional 等級。與 levelFor 取 max：cold
            // 只補警告、不壓低既有實測判定（fail-closed；
            // v24 cold 時丟棄 TTC，原生保留較高者）。
            // 面積成長 dlnA/dt：v24 首幀面積端點比
            // log(area/firstArea)/age 與既有 EMA 平滑的
            // 2×scaleRate 取大（任一證據成立即計入，
            // fail-closed）；growthTtc=2/growth。
            let histSpan = track.distHistory.count >= 2
                ? track.distHistory.last!.t
                    - track.distHistory.first!.t
                : 0
            let isCold = track.hits < 3
                || track.distHistory.count < 4
                || histSpan < 0.35
            if isCold {
                let areaNow = Double(cand.det.bbox.width
                                     * cand.det.bbox.height)
                let growing = track.firstArea > 0
                    && areaNow > track.firstArea * 1.25
                let endpointGrowth = track.firstArea > 0
                    ? Darwin.log(max(0.2, areaNow / track.firstArea))
                        / max(0.05, now - track.firstSeen)
                    : 0
                level = max(level, Self.coldLevel(
                    dist: dist, inCorridor: inCorridor,
                    bearing: bearing,
                    superClass: cand.det.superClass,
                    areaGrowth: max(2 * track.scaleRate,
                                    endpointGrowth),
                    growing: growing, hot: snap.hot))
                // cold 不顯示精確 TTC 秒數（v24）：數值 TTC
                // 仍供排序/urgent，不冒充實測倒數文字。
                ttcText = ""
            }
            // 等級遲滯帶（P1）：退出門檻高於進入，邊界不閃爍
            // （danger 進 1.2/出 1.5、caution 進 2.5/出 2.9，
            // 以折減後距離計；走廊外不套用）。
            if inCorridor, let prev = track.lastObstacle?.level,
               let effDist = dist.map({ $0 * cand.levelDistFactor }) {
                if prev == .danger, effDist < 1.5, level < .danger {
                    level = .danger
                } else if prev >= .caution, effDist < 2.9,
                          level == .clear {
                    level = .caution
                }
            }
            if conflict, inCorridor, level == .clear { level = .caution }
            // P0 #6 等級下限：裁切/貼臉框真實距離在 (0, 盲區] 內無法
            // 分辨，接近時框底永遠貼齊下緣、幾何距離永遠停在盲區不
            // 下降。走廊內可能已進 danger 半徑 → 直接 danger
            // （fail-closed，否則 tilt 偏直時 danger 永遠不觸發）；
            // 走廊外至少 caution。
            if cand.bottomClipped || cand.det.tooClose {
                if inCorridor { level = .danger }
                else if level < .caution { level = .caution }
            }
            // 警告遲滯（觸發層）：連續 triggerFrames 幀才啟動
            // 聲震等級；豁免立即觸發 = danger/貼臉/裁切/近距
            // (≤3.5m)/實測短 TTC，遲滯永不遲到危險。未啟動時
            // caution 壓 clear，障礙仍在清單擋車道/擋綠/雷達。
            // Q6 VehicleHysteresisPolicy：車輛須走廊內
            // ＋距離/TTC＋closing/growing＋信心才
            // immediate，停放車不豁免；非車輛維持
            // danger/貼臉/裁切/近距/短 TTC 豁免。
            let areaNowForPolicy = Double(
                cand.det.bbox.width * cand.det.bbox.height)
            let growingForPolicy = track.firstArea > 0
                && areaNowForPolicy > track.firstArea * 1.25
                || track.scaleRate > 0.05
            let vehicleImmediate =
                VehicleHysteresisPolicy.immediate(
                    fineLabel: cand.det.fineLabel,
                    superClass: cand.det.superClass,
                    inCorridor: inCorridor,
                    distanceM: dist,
                    ttcSeconds: ttcIsMeasured ? ttc : nil,
                    closing: closingRate > 0.3,
                    growing: growingForPolicy,
                    confidence: cand.det.score,
                    enterThreshold: Self
                        .effectiveEnterThreshold(
                            cand.det, hot: snap.hot),
                    tooClose: cand.det.tooClose
                        || cand.bottomClipped)
            let hysteresisImmediate = vehicleImmediate
                || (cand.det.superClass != .vehicle
                    && (level == .danger
                        || cand.det.tooClose
                        || cand.bottomClipped
                        || (dist ?? 99) <= 3.5
                        || (ttcIsMeasured
                            && (ttc ?? 99) <= 2.0)))
            // distinct captureT 版：同圖重送不增計數。
            let warningActive = track.hysteresis.observeSeen(
                triggerFrames: effectiveTriggerFrames,
                immediate: hysteresisImmediate,
                captureT: captureNow,
                generation: detectedBatch.generation)
            if !warningActive, level == .caution {
                level = .clear
            }
            let obstacle = Obstacle(
                id: "track-\(track.id)",
                label: Self.label(of: cand.det.superClass),
                superClass: cand.det.superClass, dist: dist, lat: lat,
                bearing: bearing,
                level: level, inCorridor: inCorridor, tooClose: tooClose,
                depthUnknown: false,
                // cold 距離粗桶呈現，不給假精確區間。
                distText: isCold
                    ? Self.fmtColdDist(dist, tooClose: tooClose)
                    : Self.fmtDist(dist, tooClose: tooClose),
                distRangeText: isCold
                    ? Self.fmtColdDist(dist, tooClose: tooClose)
                    : Self.fmtRange(dist, tooClose: tooClose,
                                    geo: geo,
                                    calibrated: cand.rangeCalibrated),
                ttcText: ttcText,
                srcText: isCold
                    ? (cand.src.isEmpty ? "新目標，距離估計中"
                       : cand.src + "；新目標，距離估計中")
                    : cand.src,
                halfWidth: halfWidth,
                widthM: measuredSpan.map { min(max($0, 0.05), 12.0) },
                // 數值 TTC：實測優先；新 track 首幀可為 provisional
                // 先驗（進等級至 caution、不顯示、不冒充實測）；
                // 皆無時以 dist/walkSpeed 先驗供目標挑選。
                ttc: ttc ?? dist.map { $0 / max(snap.walk, 0.6) },
                ttcIsMeasured: ttcIsMeasured,
                widthTruncated: widthTruncated,
                provisional: false,
                distIsUpperBound: cand.bottomClipped
                    || cand.det.tooClose,
                latUncertainty: max(
                    0.12 + (dist ?? 3)
                        * (snap.geometryCalibrated ? 0.06 : 0.16),
                    dist.flatMap {
                        geo.uncertainty(forwardM: $0,
                                        latM: lat ?? 0)?.latM
                    } ?? 0),
                clippedLeft: cand.det.clippedLeft,
                clippedRight: cand.det.clippedRight)
            track.lastObstacle = obstacle
            if let idx = tracks.firstIndex(where: { $0.id == track.id }) {
                tracks[idx] = track
            } else {
                tracks.append(track)
            }
            emittedTrackIDs.insert(track.id)
            emittedBoxes.append((cand.det.superClass, cand.det.bbox))
            result.append(obstacle)
        }

        // heading 旋轉補償（已知 coast／未知快取・coast／
        // 確認關聯共用）：擷取座標系 (dist,lat) → 目標
        // heading 座標系。右轉 Δ>0 時靜止物 bearing 左移：
        // lat' = lat·cosΔ − dist·sinΔ（yaw 符號須真機驗證）。
        // 無法旋轉（任一 yaw 未量測、|Δ|>40°、旋轉後已在
        // 身後）回 nil：呼叫端須作廢 lat／擋方向，不可回
        // 未旋轉原值冒充當下座標（轉向 P0）。
        func yawRotated(dist: Double, lat: Double,
                        fromYaw: Double?,
                        toYaw: Double?) -> (dist: Double, lat: Double)? {
            guard let fromYaw, let toYaw,
                  fromYaw.isFinite, toYaw.isFinite,
                  dist.isFinite, lat.isFinite else { return nil }
            var d = toYaw - fromYaw
            while d > 180 { d -= 360 }
            while d < -180 { d += 360 }
            guard abs(d) <= 40 else { return nil }
            let r = d * .pi / 180
            let distNow = dist * cos(r) + lat * sin(r)
            guard distNow > 0 else { return nil }
            return (max(0.2, distNow),
                    lat * cos(r) - dist * sin(r))
        }
        // 決策區間偏移的 yaw 旋轉（C-lite）：區間兩端
        // (dist, lat+off) 各自旋轉，偏移以旋轉後 lat
        // 為基準重算；任一端無法旋轉回 nil，呼叫端退
        // 對稱判定（fail-closed），不回未旋轉偏移冒充。
        func yawRotatedOffsets(dist: Double, lat: Double,
                               latLoOff: Double?,
                               latHiOff: Double?,
                               fromYaw: Double?,
                               toYaw: Double?)
            -> (loOff: Double, hiOff: Double)? {
            guard let latLoOff, let latHiOff,
                  let center = yawRotated(dist: dist, lat: lat,
                                          fromYaw: fromYaw,
                                          toYaw: toYaw),
                  let lo = yawRotated(dist: dist,
                                      lat: lat + latLoOff,
                                      fromYaw: fromYaw,
                                      toYaw: toYaw),
                  let hi = yawRotated(dist: dist,
                                      lat: lat + latHiOff,
                                      fromYaw: fromYaw,
                                      toYaw: toYaw)
            else { return nil }
            return (min(lo.lat, hi.lat) - center.lat,
                    max(lo.lat, hi.lat) - center.lat)
        }
        // 未知物被鄰近已知物覆蓋而移除時，區間併入該已知物
        // （P0）：中心距 ≤0.6m 內、未知近至 0.49m 仍被吞，
        // 舊版區間不併入，閃避車道可貼著未知柱子導。擴大
        // 覆蓋者 halfWidth 至涵蓋未知區間聯集，車道阻擋與
        // 走廊判定隨之生效。回 true = 已覆蓋併入、未知不發。
        func mergeCoveredUnknown(latNow: Double,
                                 halfWidth: Double,
                                 distNow: Double,
                                 latLoOff: Double? = nil,
                                 latHiOff: Double? = nil) -> Bool {
            guard let idx = result.firstIndex(where: { o in
                guard let oLat = o.lat, let oDist = o.dist,
                      !o.provisional else { return false }
                let centerTol = (o.halfWidth > 1.0
                                 || o.widthTruncated) ? 0.4 : 0.6
                return abs(oLat - latNow) <= centerTol
                    && abs(oDist - distNow)
                        < max(0.5, distNow * 0.25)
                    && distNow >= oDist - 0.5
            }), let oLat = result[idx].lat else { return false }
            // C-lite：未知決策區間（有偏移時）為真區間，
            // 無偏移退對稱 latNow±halfWidth（fail-closed）。
            // halfWidth 擴大涵蓋區間聯集（avoidDirection
            // 對稱保守不放寬）；inCorridor 只在區間與
            // 走廊 [-0.3, 0.3] 真重疊時點亮，不以擴大後
            // 的對稱半寬假裝侵入（右牆 [0.7, 2] 被覆蓋
            // 合併後仍不進走廊）。
            let intervalLo = latLoOff.map { latNow + $0 }
                ?? (latNow - halfWidth)
            let intervalHi = latHiOff.map { latNow + $0 }
                ?? (latNow + halfWidth)
            result[idx].halfWidth = max(
                result[idx].halfWidth,
                oLat - intervalLo,
                intervalHi - oLat)
            if intervalHi >= -GroundGeometry.corridorHalfWidthM, intervalLo <= GroundGeometry.corridorHalfWidthM {
                result[idx].inCorridor = true
            }
            return true
        }

        // Coasting（消失預測層）：本幀未關聯的 track 以 Kalman
        // 預測框撐著沿用上一幀障礙（其他物體還在時漏偵測的
        // 那個也不消失）；上限 whichever-first：消失
        // predictMissFrames 幀（預設 5）或 coastSeconds 0.9s，
        // 過熱降載時時間先到、不讓鬼影變久。警告取消層：
        // 連續消失超過 warningCancelFrames 幀（預設 5）後
        // hysteresis 取消、不再發出。保留窗 2.5s 只供重現
        // 關聯繼承歷史，不發出舊障礙。
        for ti in tracks.indices
        where !emittedTrackIDs.contains(tracks[ti].id) {
            // 每個 evaluable 幀未關聯即記一消失幀（遲滯取消計數）。
            tracks[ti].hysteresis.observeMissed(
                cancelFrames: effectiveCancelFrames)
            let track = tracks[ti]
            // 發出上限取預測/取消兩參數大者：cancel>predict 時
            // 警告撐到取消幀、predict>cancel 時取消後只剩
            // 預測存在（等級壓 clear，見 append 前），兩參數
            // 各自有效、互不遮蔽。
            // predict 幀數由下方 coastSeconds 時間
            // 天花板封頂（低 fps 不拉長鬼影），cancel
            // 用 effectiveCancelFrames 時間換算。
            guard track.hysteresis.missedFrames
                    <= max(snap.hot.predictMissFrames,
                           effectiveCancelFrames),
                  now - track.lastSeen
                    <= TrackingConfig.coastSeconds,
                  var coasted = track.lastObstacle else { continue }
            // Coasting 只以實測接近速率外推（P0-3/第2輪A
            // P0-4）：快速接近者（對向行人/車輛）以
            // lastClosingRate 外推。無實測（lastClosingRate
            // ≤0.3，含靜止與無歷史，兩者在此不可分）不得以
            // 步速先驗外推——站著不動也會被壓進 danger 並
            // 產生假閃避方向。無實測時距離凍結在最後實測、
            // 等級只保留不靠外推升級、標 coastUncertain
            // 只警告不指方向（publish 強制 stop）；不確定性
            // 仍隨年齡放大 halfWidth/latUncertainty。等級
            // 折減與顯示區間沿用該 track 原值。
            let coastMeasured = track.lastClosingRate > 0.3
            let coastAge = max(0, now - track.lastSeen)
            // lastClosingRate 寫入時已受分級 closingCap 封頂
            // （含快速接近放寬），此處只留 walk+12 絕對天花板，
            // 不可再壓回 walk+2.5 使 coasting danger 遲到。
            let coastRate = coastMeasured
                ? min(track.lastClosingRate, snap.walk + 12)
                : 0
            coasted.coastUncertain = !coastMeasured
            // 轉向補償（P0）：coast 座標是 lastSeen 座標系，
            // 依 Δyaw 旋轉；無法旋轉作廢 lat（nil 使車道
            // 全擋、coastUncertain 使 publish 擋方向），
            // inCorridor 保守為真只警告不指方向。
            var coastYawInvalid = false
            if let lat0 = coasted.lat {
                if let dist0 = coasted.dist,
                   let rotated = yawRotated(
                       dist: dist0, lat: lat0,
                       fromYaw: track.lastYawDeg,
                       toYaw: snap.yaw) {
                    coasted.dist = rotated.dist
                    coasted.lat = rotated.lat
                } else {
                    coastYawInvalid = true
                    coasted.lat = nil
                    coasted.bearing = 0
                    coasted.inCorridor = true
                    coasted.coastUncertain = true
                    coasted.halfWidth += 0.6
                    coasted.latUncertainty += 0.6
                }
            }
            if let d = coasted.dist {
                let extrapolated = max(0.2, d - coastRate * coastAge)
                // coasting lat 模型修正（第5輪P1）：直線步行
                // 接近靜止障礙時 lat（橫向公尺）不變、變的
                // 是 bearing；舊等比縮小把側邊障礙假裝移入
                // 走廊中心。lat 保持、bearing 重算、不確定性
                // 隨 coast 年齡放大進 halfWidth。
                if let lat = coasted.lat {
                    coasted.bearing = atan2(lat, extrapolated)
                        * 180 / .pi
                    coasted.halfWidth += coastAge * 0.3
                    coasted.latUncertainty += coastAge * 0.3
                }
                // 走廊判定隨縮放後 lat 重算（第4輪A P0-2）：
                // 舊版 lat 縮了、inCorridor 凍結，接近中由走廊
                // 外移入走廊的 coasting 目標永遠不進 warnTarget，
                // 等級還被走廊外規則壓頂。等級只升不降（下方），
                // inCorridor 本身如實更新供目標挑選。
                if let lat = coasted.lat {
                    // 與主判定同語意：區間含裁切側延伸，
                    // 並以 latInterval（yaw/比例不確定性）
                    // 複核，coasting 不可把跨線提示降成線外。
                    let lo = lat - coasted.halfWidth
                        - (coasted.clippedLeft ? 0.4 : 0)
                    let hi = lat + coasted.halfWidth
                        + (coasted.clippedRight ? 0.4 : 0)
                    coasted.inCorridor =
                        (lo <= GroundGeometry.corridorHalfWidthM
                         && hi >= -GroundGeometry.corridorHalfWidthM)
                        || (geo.latInterval(
                                latM: lat,
                                halfWidthM: coasted.halfWidth,
                                atForwardM: extrapolated).map {
                                $0.left <= GroundGeometry.corridorHalfWidthM
                                    && $0.right >= -GroundGeometry.corridorHalfWidthM
                            } ?? false)
                }
                coasted.dist = extrapolated
                coasted.tooClose = coasted.tooClose || extrapolated < 0.8
                // 無實測時 ttc 只作排序先驗（dist/步速），
                // ttcIsMeasured=false 且不進等級判定。
                let coastTTC = coastMeasured
                    ? extrapolated / max(coastRate, 0.6)
                    : extrapolated / max(snap.walk, 0.6)
                let newLevel = Self.levelFor(
                    dist: extrapolated * track.lastLevelFactor,
                    inCorridor: coasted.inCorridor,
                    ttc: coastMeasured ? coastTTC : nil,
                    closing: track.lastClosingRate, hot: snap.hot)
                if newLevel > coasted.level { coasted.level = newLevel }
                coasted.ttc = coastTTC
                coasted.ttcIsMeasured = coastMeasured
                coasted.distText = Self.fmtDist(
                    extrapolated, tooClose: coasted.tooClose)
                coasted.distRangeText = Self.fmtRange(
                    extrapolated, tooClose: coasted.tooClose,
                    geo: geo, calibrated: track.lastRangeCalibrated)
            }
            coasted.ttcText = ""
            coasted.srcText = coastYawInvalid
                ? "短暫漏偵測，轉向後橫向位置無法確認，不給閃避方向"
                : coastMeasured
                ? "短暫漏偵測，距離以實測接近速率外推"
                : "短暫漏偵測，無實測接近速率，距離未外推，不給閃避方向"
            // 取消層生效：消失超過 cancelFrames 後警告取消，
            // 即使預測撐框未到期也只剩 clear 存在標記。
            if !track.hysteresis.active,
               track.hysteresis.missedFrames
                   > effectiveCancelFrames,
               coasted.level == .caution {
                coasted.level = .clear
            }
            result.append(coasted)
        }

        // 未知障礙層（柱子）：連通區塊掃描（P0 #3，最多 3 塊），
        // 逐塊 2 張確認（≤1.8m 1 張）。方向/走廊依區塊中心 lat，
        // 不再永遠正前方。
        // P0 #4：深度非同步後同一張圖被多幀偵測重用——只在新圖到達
        // 時掃描＋計確認，結果快取供同圖期間每幀沿用；否則同一張圖
        // 每幀重掃會把 2 張確認灌水成瞬間確認。
        // 深度掃描狀態拆分（第5輪P0-4）：有圖/未過期/已掃描
        // 且可評估是三件事，混成 depthFresh 會支撐假綠。
        let depthHasMap = depthMap != nil
        var depthScanEvaluable = false
        var depthScannedCaptureT: TimeInterval? = nil
        // heading 旋轉補償見上方共用 yawRotated（無法旋轉
        // 回 nil，呼叫端作廢 lat／擋方向，不回原值）。
        // 已確認/近距 provisional 未知轉 coasting（第5輪
        // P0-5）：深度過期/unevaluable 時消失改為短窗沿用。
        func convertCachedToCoast() {
            for c in unknownCached
            where !c.provisional || c.dist <= 3.0 {
                if unknownCoast.contains(where: {
                    abs($0.lat - c.lat) < 0.5
                        && abs($0.t - c.captureT) < 0.01
                }) { continue }
                unknownCoast.append(
                    (c.lat, c.dist, c.captureT, c.rate,
                     c.levelRaw, c.halfWidth, c.bearing,
                     c.captureT + 1.6, c.widthTruncated,
                     // 快取自存擷取 yaw：深度過期時 depthPose
                     // 為 nil，舊版 yaw=nil 永不旋轉（P0）。
                     c.yaw, c.blocksAhead,
                     c.maxCautionOnly, c.measuredWidthM,
                     c.latLoOff, c.latHiOff))
            }
            unknownCached = []
        }
        if let depthMap, let depthGeo, let depthPose {
            // [] 語意（第3輪整合）：unknownObstacles 回 [] 可能
            // 是「掃了、沒看到」，也可能是過期/結構異常/幾何
            // 不可評估/閘門拒絕（同圖重掃）。後者不可當「沒
            // 看到」清確認軌跡，否則姿態短暫出界就把已確認
            // 未知物與確認計數全洗掉。呼叫前先預檢所有可預檢
            // 的拒絕條件（新鮮度/結構/擷取姿態可評估比例/
            // captureT 嚴格遞增）；預檢不過不掃、不消耗
            // unknownScannedCaptureT、不清軌跡，已確認者由
            // coasting 沿用。預檢通過後的 [] 才當真「沒看到」。
            // session 傳 frame.generation：中斷/重啟後閘門自動
            // 重置，新 session 的圖不被舊閘門擋成假 []。
            let scanNow = Date().timeIntervalSince1970
            var evaluableSamples = 0
            var totalSamples = 0
            if depthMap.captureT != unknownScannedCaptureT {
                for iy in 0...20 {
                    for ix in 0...20 {
                        totalSamples += 1
                        let u = Double(ix) / 20
                        let v = Double(iy) / 20
                        if let expected = depthGeo.expectedGroundZ(
                               vBottom: v, tiltDeg: depthPose.tiltDeg,
                               uCenter: u, rollDeg: depthPose.rollDeg),
                           let factor = depthGeo.depthZToHorizontalFactor(
                               v: v, tiltDeg: depthPose.tiltDeg,
                               uCenter: u, rollDeg: depthPose.rollDeg),
                           depthGeo.lateralFactor(
                               u: u, v: v, tiltDeg: depthPose.tiltDeg,
                               rollDeg: depthPose.rollDeg) != nil,
                           expected * factor > 0.5 {
                            evaluableSamples += 1
                        }
                    }
                }
            }
            // 有效姿態（tilt 50–90、roll ≤25）可評估比例約
            // 0.37–0.92（複算），門檻 0.20 遠高於 DepthEstimator
            // 內部 1/20 釋放閘門線，預檢通過即內部不會因幾何
            // 不可評估回假 []。
            // validRect 像素區非空亦須預檢（第4輪A P1-6）：
            // DepthEstimator 對空 valid 區在閘門前回 []，預檢
            // 未含此項時該 [] 被當「掃了沒看到」清確認軌跡。
            let validPixelNonEmpty =
                Int(Double(depthMap.validRect.minX)
                    * Double(depthMap.width))
                    < Int(Double(depthMap.validRect.maxX)
                          * Double(depthMap.width))
                && Int(Double(depthMap.validRect.minY)
                       * Double(depthMap.height))
                    < Int(Double(depthMap.validRect.maxY)
                          * Double(depthMap.height))
            let scanEvaluable = depthMap.isFresh(now: scanNow)
                && depthMap.isStructurallySane
                && validPixelNonEmpty
                && depthMap.captureT > unknownScannedCaptureT
                && totalSamples > 0
                && Double(evaluableSamples) / Double(totalSamples) >= 0.20
            depthScanEvaluable = scanEvaluable
                || (depthMap.captureT == unknownScannedCaptureT
                    && depthMap.captureT
                        != unknownUnevaluableCaptureT)
            if depthMap.captureT == unknownScannedCaptureT,
               depthMap.captureT != unknownUnevaluableCaptureT {
                depthScannedCaptureT = depthMap.captureT
            }
            if depthMap.captureT != unknownScannedCaptureT,
               !scanEvaluable {
                // unevaluable 不消失（P0-5）：舊快取轉
                // coasting；本圖未掃描狀態由 publish 降級，
                // 不可支撐綠（P0-3）。
                convertCachedToCoast()
            }
            if depthMap.captureT != unknownScannedCaptureT,
               scanEvaluable {
                unknownScannedCaptureT = depthMap.captureT
                depthScannedCaptureT = depthMap.captureT
                unknownCached = []
                // 預期地面用 expectedGroundZ（光軸 z，與模型輸出
                // 同定義）；三個 closure 皆 (u, v) 新介面，順序
                // 不可寫反；姿態/幾何用擷取當下者。lateralFactor
                // 回 Optional（不可評估 nil），不用 lateral()
                // 的退回近似冒充。回傳距離已換算水平距離、lat
                // 已是橫向公尺。未校準圖的自適應門檻 clamp 在
                // DepthEstimator 內（0.50–0.85），校準宣稱經
                // applyScaleSetting 正確進圖後才走固定 0.75。
                // 掃描範圍涵蓋閃避車道（第5輪P0-1）：舊版
                // 只回走廊內者、掃描半寬 1.5m < 車道外緣
                // 2.15m，車道柱子被丟棄。DepthEstimator
                // detailed 版內部 laneHalf=max(corridor+1.6,
                // 2.2) 回車道相關者，corridorHalfM 為 0.3（總寬 60cm）
                // 真走廊語意（牆面分類依此）；maxCount 3→8
                // 防擠掉，truncated 標飽和。用 detailed 版
                // 取得 evaluable/truncated，不再以 [] 猜語意。
                let timingScanStart = ProcessInfo.processInfo.systemUptime
                let scan = depth.unknownObstaclesDetailed(
                    in: depthMap,
                    corridorHalfM: GroundGeometry.corridorHalfWidthM, maxCount: 8,
                    session: frame.generation, now: scanNow,
                    expectedTiltDeg: depthPose.tiltDeg,
                    expectedRollDeg: depthPose.rollDeg,
                    expectedGroundZ: { u, v in
                        depthGeo.expectedGroundZ(
                            vBottom: v, tiltDeg: depthPose.tiltDeg,
                            uCenter: u, rollDeg: depthPose.rollDeg)
                    },
                    zToHorizontalFactor: { u, v in
                        depthGeo.depthZToHorizontalFactor(
                            v: v, tiltDeg: depthPose.tiltDeg,
                            uCenter: u, rollDeg: depthPose.rollDeg)
                    },
                    lateralFactor: { u, v in
                        depthGeo.lateralFactor(
                            u: u, v: v, tiltDeg: depthPose.tiltDeg,
                            rollDeg: depthPose.rollDeg)
                    })
                timingScan = ProcessInfo.processInfo.systemUptime
                    - timingScanStart
                let unknowns = scan.evaluable ? scan.obstacles : []
                // 左右側牆（深度點雲 RANSAC）：與未知掃描同圖
                // 同姿態，只在新圖可評估時更新平滑窗；結果只供
                // 顯示，不進等級/走廊/方向判定。
                if scan.evaluable {
                    // 姿態閘門外（roll>25/tilt 出接受域）不進
                    // 平滑窗並重置，扶正後不復活側傾期間牆線。
                    if abs(snap.roll)
                        > GroundGeometry.maxRollDegForWarning
                        || !depthGeo.isTiltAccepted(
                            rawTiltDeg: snap.tilt) {
                        sideWallTracker.reset()
                        sideWallSmoothed = SideWallDetector.Pair()
                    } else {
                        let timingWallStart = ProcessInfo
                            .processInfo.systemUptime
                        let rawSideWalls = SideWallDetector.detect(
                            map: depthMap, geometry: depthGeo,
                            correction: depthPose.correction)
                        sideWallSmoothed = sideWallTracker.update(
                            rawSideWalls)
                        timingSideWall = ProcessInfo.processInfo
                            .systemUptime - timingWallStart
                    }
                }
                if !scan.evaluable {
                    // 內部判定 unevaluable（覆蓋率/姿態不符
                    // 等）：不當「沒看到」，舊快取轉
                    // coasting、publish 降級擋方向（P0-3/5）。
                    depthScanEvaluable = false
                    depthScannedCaptureT = nil
                    unknownUnevaluableCaptureT = depthMap.captureT
                    convertCachedToCoast()
                    // 確認軌跡保留不清空，近者轉 coasting。
                    for prev in unknownTracks
                    where prev.count >= 2 || prev.dist <= 3.0 {
                        if unknownCoast.contains(where: {
                            abs($0.lat - prev.lat) < 0.5
                                && abs($0.t - prev.t) < 0.01
                        }) { continue }
                        unknownCoast.append(
                            (prev.lat, prev.dist, prev.t,
                             prev.rate, prev.levelRaw,
                             prev.halfWidth, prev.bearing,
                             prev.t + 1.6, prev.widthTruncated,
                             // prev 自存擷取 yaw，不可用本張
                             // unevaluable 圖的 yaw（P0）。
                             prev.yaw, prev.blocksAhead,
                             prev.maxCautionOnly,
                             prev.measuredWidthM,
                             prev.latLoOff, prev.latHiOff))
                    }
                }
                // resultTruncated 降級已接（第5輪整合）：
                // 掃描截斷（整體或逐塊旗標）標飽和，publish
                // 降級＋擋方向，不把回傳清單當完整場景。
                // 飽和隨快取保存至新掃描（P0）：同圖後續幀
                // 不重掃，局部旗標只擋一幀、次幀假淨空。
                // 可評估新掃描才更新（未飽和即清）；unevaluable
                // 不清舊飽和，只可再標飽和。
                // 分車道消費（整合接線）：truncated 成因拆分
                // ——側車道覆蓋不足只擋不足側方向（下方
                // lane 旗標隨 publish 傳入 avoidDirection），
                // 不再全擋；其餘成因（落差候選存在、窄條
                // 丟棄餘部、達 maxCount 上限、或 truncated
                // 無法以側車道解釋者如寬塊被拒）維持保守
                // fallback 全擋（unknownScanSaturated）。
                // 殘留：寬塊被拒（rejectedWideLaneBlock）
                // 未由 DepthEstimator 暴露旗標，若與側車道
                // 不足同幀發生會被歸入分側處理，可評估側
                // 方向仍可能導向被拒寬塊（已知偵測覆蓋與
                // 車道淨空檢查為部分緩解）。
                let sideLaneInsufficient = !scan.laneEvaluableLeft
                    || !scan.laneEvaluableRight
                // Q6 消費 rejectedWideLaneBlock/
                // saturatedNear/saturated：被拒寬塊與
                // 近距飽和進飽和揭露，不沉默當淨空。
                let otherScanSaturated = scan.hasDropOffCandidate
                    || scan.stripRemainderDiscarded
                    || scan.rejectedWideLaneBlock
                    || scan.saturatedNear
                    || unknowns.count >= 8
                    || (scan.truncated && !sideLaneInsufficient)
                if !scan.coverageBands.isEmpty {
                    unknownCoverageBands = scan.coverageBands
                    unknownMaxContinuousUnknownM =
                        scan.maxContinuousUnknownM
                    unknownMaxContinuousUnknownLane =
                        scan.maxContinuousUnknownLane
                }
                if scan.evaluable {
                    unknownRejectedWideLaneBlock =
                        scan.rejectedWideLaneBlock
                    unknownSaturatedNear = scan.saturatedNear
                    // confirmation 只認 distinct
                    // captureT（掃描閘門外第二道）。
                    _ = unknownConfirmation.register(
                        captureT: scan.captureT,
                        generation: scan.generation)
                } else if scan.rejectedWideLaneBlock
                    || scan.saturatedNear {
                    unknownRejectedWideLaneBlock = true
                    unknownSaturatedNear =
                        unknownSaturatedNear || scan.saturatedNear
                }
                if scan.evaluable {
                    unknownScanSaturated = otherScanSaturated
                    unknownLaneUnevaluableLeft =
                        !scan.laneEvaluableLeft
                    unknownLaneUnevaluableRight =
                        !scan.laneEvaluableRight
                    // TierA/TierB 側平面只擋該側閃避（右牆維修
                    // A）：不進 otherScanSaturated/truncated、
                    // 不降級、不擋綠。
                    unknownSidePlaneBlockedLeft =
                        scan.sidePlaneBlockedLeft
                    unknownSidePlaneBlockedRight =
                        scan.sidePlaneBlockedRight
                    // dropOffUnevaluable 降級（整合接線）：
                    // k 估不出、落差層整層缺席，truncated
                    // 不含此因，須獨立消費降級＋擋方向。
                    unknownDropOffUnevaluable =
                        !scan.dropOffEvaluable
                } else if otherScanSaturated || scan.truncated {
                    // unevaluable 不清舊旗標，只可再標飽和；
                    // 本幀方向另由 depthScanEvaluable 全擋。
                    unknownScanSaturated = true
                }
                if unknownScanSaturated {
                    obstacleSaturated = true
                }
                // 逐塊與上一張圖的軌跡一對一關聯計確認；被已知偵測
                // 覆蓋也照計，覆蓋只在發出時逐幀過濾，偵測消失後
                // 不必重新確認。
                // 關聯門檻配合步行位移：深度圖間隔約 1 秒、步行
                // 1.4m/s，靜止柱子兩張圖距離差就約 1.4m，舊門檻
                // 距離差 <0.6m 使 1.8m 外的未知障礙永遠湊不到
                // 2 張確認。以預期接近修正：新距離應落在
                // [舊距離 − 最大接近速率×dt − 0.6, 舊距離 + 0.6]。
                // 最大接近速率不可只用步速：closing>約2m/s
                // （對向人/車）兩圖距離差即超步速×dt+0.6，
                // 關聯失敗重置 count、rate 永遠量不到。容忍
                // 依 rate 放大——首轉以步速+2.5（與已知軌跡
                // closing 上限一致）為物理上限，已有實測
                // rate 者再依 rate×1.3+0.5 放寬加速；lat
                // 門檻亦隨超步速的接近量放大。軌跡超過
                // 2.5 秒未更新視為過期，不跨長間隔湊確認。
                // 多個候選軌跡時取誤差最小者一對一配對。
                if scan.evaluable {
                var prevTracks = unknownTracks.filter {
                    depthMap.captureT - $0.t <= 2.5
                }
                var nextTracks: [(lat: Double, dist: Double, count: Int,
                                  t: TimeInterval, rate: Double,
                                  levelRaw: Int, halfWidth: Double,
                                  bearing: Double,
                                  widthTruncated: Bool,
                                  blocksAhead: Bool,
                                  maxCautionOnly: Bool,
                                  yaw: Double?,
                                  measuredWidthM: Double?,
                                  latLoOff: Double?,
                                  latHiOff: Double?)] = []
                for unk in unknowns {
                    var best: (index: Int, error: Double,
                               prevDist: Double)?
                    for (i, prev) in prevTracks.enumerated() {
                        let dt = depthMap.captureT - prev.t
                        guard dt > 0 else { continue }
                        // 關聯前 yaw 補償（P0）：prev 是上一張
                        // 圖座標系，3m 柱轉 15° lat 移 0.78m
                        // 超容忍、確認湊不滿。先旋轉到本圖
                        // heading 再比 lat/距離；無法旋轉不
                        // 湊確認（count 重置、prev 轉 coast）。
                        guard let prevRot = yawRotated(
                            dist: prev.dist, lat: prev.lat,
                            fromYaw: prev.yaw,
                            toYaw: depthPose.yawDeg)
                        else { continue }
                        // 本配對隱含接近速率：首轉尚無 prev.rate
                        // 時，快速接近只能由距離差本身辨認，
                        // lat 容忍據此與 prev.rate 取大者放大。
                        let impliedRate = max(
                            0, (prevRot.dist - unk.distance) / dt)
                        let fastExcess = max(
                            0, max(prev.rate, impliedRate)
                                - max(snap.walk, 0))
                        let latTol = min(
                            0.4 + 0.15 * dt + 0.15 * fastExcess * dt,
                            1.0)
                        let latDiff = abs(prevRot.lat - unk.latM)
                        guard latDiff < latTol else { continue }
                        let maxApproachRate = max(
                            max(snap.walk, 0) + 2.5,
                            prev.rate * 1.3 + 0.5)
                        guard unk.distance <= prevRot.dist + 0.6,
                              unk.distance >= prevRot.dist
                                - maxApproachRate * dt - 0.6
                        else { continue }
                        // 誤差：lat 偏差＋距離偏離預期位置（有
                        // 實測 rate 用 rate 外推，否則步速中點），
                        // 寬容忍不讓鄰近異物搶走正確配對。
                        let predictedApproach = prev.rate > 0.3
                            ? prev.rate * dt
                            : max(snap.walk, 0) * dt / 2
                        let midDist = prevRot.dist - predictedApproach
                        let error = latDiff + abs(unk.distance - midDist) * 0.5
                        if best == nil || error < best!.error {
                            best = (i, error, prevRot.dist)
                        }
                    }
                    var count = 1
                    // 實測接近速率：逐圖距離變化即運動證據，
                    // 靜止時速率≈0、圖齡補償不以步速棘輪壓近。
                    // 無前圖（首圖）無證據不可當靜止：rate 以
                    // 負值編碼步速先驗（-walk），發出/coasting
                    // 以 |rate|×圖齡全額補償（柱首圖 2.7m 走近
                    // 1.0m 不可仍停 caution），但 rate>0.3 的
                    // ttcIsMeasured/coastUncertain 判定不受先驗
                    // 污染（負值恆非實測）。有前圖後 rate 改為
                    // 實測值（≥0），靜止證據才撤銷補償。
                    var rate = -max(snap.walk, 0)
                    var prevLevelRaw = WarningLevel.clear.rawValue
                    if let best {
                        let prev = prevTracks[best.index]
                        count = prev.count + 1
                        let dt = max(depthMap.captureT - prev.t, 0.01)
                        // 接近速率以 yaw 補償後 prev 前向距離
                        // 計，轉向造成的 dist 變化不算接近。
                        let observed = (best.prevDist - unk.distance) / dt
                        // 上限與已知軌跡一致（步速+對向2.5）：
                        // 舊步速+1.5 把 3.9m/s 接近壓成 2.9，
                        // TTC 系統性高估、danger 遲到。
                        rate = min(max(observed, 0), snap.walk + 2.5)
                        prevLevelRaw = prev.levelRaw
                        prevTracks.remove(at: best.index)
                    }
                    // 本圖等級（含遲滯，P1-12）先算好存回軌跡，
                    // 下一張圖/沿用期間以此為遲滯基準，邊界不閃爍。
                    let levelFactor = depthMap.scaleCalibrated ? 0.82 : 0.70
                    // C-lite：決策區間與走廊重疊判定（貼邊
                    // 算進）；無區間退對稱（fail-closed）。
                    let inCorridorNow: Bool = {
                        if let lo = unk.latLoM,
                           let hi = unk.latHiM {
                            return hi >= -GroundGeometry.corridorHalfWidthM && lo <= GroundGeometry.corridorHalfWidthM
                        }
                        return abs(unk.latM)
                            <= GroundGeometry.corridorHalfWidthM + unk.halfWidthM
                    }()
                    // 實測 rate/TTC 進等級（與已知軌跡同慣例：
                    // TTC 以原始距離/rate 計，距離折減不重複
                    // 折進 TTC）：4m、rate2.9 真 TTC1.38s 須
                    // danger，不可因折減距離2.8m>2.5 又傳
                    // ttc:nil 而 clear 沉默。rate≤0.3 無實測
                    // 接近證據，不給 TTC 冒充。
                    var lvl = Self.levelFor(
                        dist: unk.distance * levelFactor,
                        inCorridor: inCorridorNow,
                        ttc: rate > 0.3 ? unk.distance / rate : nil,
                        closing: rate, hot: snap.hot)
                    let prevLevel = WarningLevel(
                        rawValue: prevLevelRaw) ?? .clear
                    if inCorridorNow {
                        let eff = unk.distance * levelFactor
                        if prevLevel == .danger, eff < 1.5,
                           lvl < .danger { lvl = .danger }
                        else if prevLevel >= .caution, eff < 2.9,
                                lvl == .clear { lvl = .caution }
                    }
                    // strength/maxCautionOnly（第5輪整合）：
                    // weak 封頂 caution 且須 3 圖確認，近距
                    // provisional 亦維持封頂（快取/coasting
                    // 重算時同樣套用，見下方）。
                    let cautionOnly = unk.maxCautionOnly
                        || unk.strength == .weak
                    if cautionOnly, lvl > .caution {
                        lvl = .caution
                    }
                    let requiredConfirmations = max(
                        unk.requiredConfirmations,
                        unk.strength == .weak ? 3 : 2)
                    // 決策區間偏移（相對 latM）與實測寬度
                    // 貫穿三 tuple（右牆維修 B/C-lite）。
                    let unkLatLoOff = unk.latLoM.map {
                        $0 - unk.latM
                    }
                    let unkLatHiOff = unk.latHiM.map {
                        $0 - unk.latM
                    }
                    nextTracks.append((unk.latM, unk.distance, count,
                                       depthMap.captureT, rate,
                                       lvl.rawValue, unk.halfWidthM,
                                       unk.bearingDeg,
                                       unk.widthTruncated,
                                       unk.blocksAhead, cautionOnly,
                                       depthPose.yawDeg,
                                       unk.measuredWidthM,
                                       unkLatLoOff, unkLatHiOff))
                    // 快速接近不等 2 圖（第5輪P0-3）：深度
                    // 間隔約 1 秒，3m 外單圖未知下一張圖前
                    // 已走近 1.4m。單圖一律進快取標
                    // provisional（擋車道/綠燈），caution
                    // 以上由 publish 給聲震（遠距 stop）。
                    // levelRaw 存本圖
                    // lvl（舊存 prev，遲滯基準永遠慢一圖）。
                    unknownCached.append(
                        (unk.distance, unk.latM, unk.bearingDeg,
                         depthMap.captureT, unk.halfWidthM,
                         rate, lvl.rawValue, unk.widthTruncated,
                         !(count >= requiredConfirmations
                           || unk.distance <= 1.8),
                         unk.blocksAhead, cautionOnly,
                         depthPose.yawDeg, unk.measuredWidthM,
                         unkLatLoOff, unkLatHiOff))
                }
                // 未配對的已確認軌跡轉 coasting（第2輪A P1-13）：
                // 新圖掃不到不代表物體消失（遮擋/掃描門檻抖動），
                // 短窗（擷取後 1.6 秒內）外推沿用，過期自動丟。
                for prev in prevTracks
                where prev.count >= 2 || prev.dist <= 3.0 {
                    unknownCoast.removeAll {
                        abs($0.lat - prev.lat) < 0.5
                    }
                    unknownCoast.append(
                        (prev.lat, prev.dist, prev.t, prev.rate,
                         prev.levelRaw, prev.halfWidth, prev.bearing,
                         prev.t + 1.6, prev.widthTruncated,
                         // prev 自存擷取 yaw，不可用本圖 yaw。
                         prev.yaw, prev.blocksAhead,
                         prev.maxCautionOnly, prev.measuredWidthM,
                         prev.latLoOff, prev.latHiOff))
                }
                unknownTracks = nextTracks
                }
            }
            // 快取沿用前查圖齡：以當下時間（非幀開始時刻）驗
            // isFresh 1.2 秒，推論耗時期間圖過期就不再沿用舊未知
            // 位置報警告（步行 1.2 秒已移動約 1.68m，舊距離高估
            // 剩餘距離）；下一幀 freshDepthSnapshot 回 nil 會清快取。
            let cacheFresh = depthMap.isFresh(
                now: Date().timeIntervalSince1970)
            for (i, cached) in unknownCached.enumerated()
            where cacheFresh && cached.captureT == depthMap.captureT {
                // 圖齡補償：rate≥0 為實測接近速率（靜止≈0
                // 不壓近）；rate<0 為首圖無證據的步速先驗，
                // 以 |rate|×圖齡全額補償（舊 0.8m/25% 上限
                // 遠小於位移，柱走近 1.0m 仍報遠）。只以
                // 距離 60% 封頂防外推穿物。
                let age = max(0, Date().timeIntervalSince1970
                                  - cached.captureT)
                let comp = min(abs(cached.rate) * age,
                               cached.dist * 0.6)
                // lat 不等比縮小（靜止障礙 lat 不變）；先以
                // heading 差旋轉擷取座標系，再扣接近量。
                // 無法旋轉（yaw 未量測/|Δyaw|>40°）作廢 lat：
                // nil＋coastUncertain 擋方向、inCorridor
                // 保守為真，不回未旋轉原值（P0）。
                let rotated = yawRotated(
                    dist: cached.dist, lat: cached.lat,
                    fromYaw: cached.yaw, toYaw: snap.yaw)
                let distNow = max(0.2,
                                  (rotated?.dist ?? cached.dist) - comp)
                let latNow = rotated?.lat
                let halfWidth = cached.halfWidth
                    + distNow * (depthMap.scaleCalibrated
                                 ? 0.05 : 0.14)
                    + (rotated == nil ? 0.6 : 0)
                // 覆蓋判斷用 distNow（第2輪A P0-7）；coverage
                // 收緊（第5輪P0-3）：須中心接近、距離接近，
                // 且未知不可明顯更近；寬/截斷已知物只認
                // 中心距 <0.4m。被覆蓋移除時區間併入覆蓋者
                // 車道阻擋（mergeCoveredUnknown，P0），不整根吞。
                // C-lite 區間偏移隨 yaw 旋轉；無法旋轉
                // 回 nil 退對稱判定（fail-closed）。
                let cachedOffsets = yawRotatedOffsets(
                    dist: cached.dist, lat: cached.lat,
                    latLoOff: cached.latLoOff,
                    latHiOff: cached.latHiOff,
                    fromYaw: cached.yaw, toYaw: snap.yaw)
                let coveredByDetection = latNow.map {
                    mergeCoveredUnknown(
                        latNow: $0, halfWidth: halfWidth,
                        distNow: distNow,
                        latLoOff: cachedOffsets?.loOff,
                        latHiOff: cachedOffsets?.hiOff)
                } ?? false
                if !coveredByDetection {
                    let inCorridor = latNow.map { lat in
                        if let cachedOffsets {
                            return lat + cachedOffsets.hiOff >= -GroundGeometry.corridorHalfWidthM
                                && lat + cachedOffsets.loOff <= GroundGeometry.corridorHalfWidthM
                        }
                        return abs(lat) <= GroundGeometry.corridorHalfWidthM + halfWidth
                    } ?? true
                    let levelFactor = depthMap.scaleCalibrated ? 0.82 : 0.70
                    // 已確認/快取未知同樣以實測 rate/TTC 定
                    // 等級，不可掃描當下算 danger、發出時傳
                    // ttc:nil 洗回 clear（4m rate2.9 沉默）。
                    var level = Self.levelFor(
                        dist: distNow * levelFactor,
                        inCorridor: inCorridor,
                        ttc: cached.rate > 0.3
                            ? distNow / cached.rate : nil,
                        closing: cached.rate, hot: snap.hot)
                    // 遲滯（P1-12）：與已知障礙同帶寬。
                    let prevLevel = WarningLevel(
                        rawValue: cached.levelRaw) ?? .clear
                    if inCorridor {
                        let eff = distNow * levelFactor
                        if prevLevel == .danger, eff < 1.5,
                           level < .danger { level = .danger }
                        else if prevLevel >= .caution, eff < 2.9,
                                level == .clear { level = .caution }
                    }
                    // 未知 provisional 無 cold 分支，給與已知
                    // cold 相同的走廊內 ≤4.5m caution 下限：
                    // 單圖尚無 rate 時 4m 未知不可 clear 沉默
                    // 到 3.2m，publish 以 stop 給聲震。
                    if cached.provisional, inCorridor,
                       distNow <= max(1.8 + snap.walk, 4.5),
                       level < .caution { level = .caution }
                    // weak 封頂維持（第5輪整合）：重算等級
                    // 不可把 weak 洗成 danger。
                    if cached.maxCautionOnly, level > .caution {
                        level = .caution
                    }
                    result.append(Obstacle(
                        id: "unknown-\(i)", label: "未知障礙",
                        superClass: .unknown,
                        dist: distNow, lat: latNow,
                        bearing: latNow.map {
                            atan2($0, distNow) * 180 / .pi
                        } ?? 0,
                        level: level, inCorridor: inCorridor,
                        tooClose: distNow < 0.8, depthUnknown: true,
                        distText: Self.fmtDist(distNow,
                                               tooClose: distNow < 0.8),
                        distRangeText: Self.fmtRange(
                            distNow, tooClose: distNow < 0.8,
                            geo: geo, calibrated: depthMap.scaleCalibrated),
                        ttcText: "",
                        srcText: rotated == nil
                            ? "深度未知障礙層，轉向後橫向位置無法確認，不給閃避方向"
                            : "深度未知障礙層（圖齡已補償）",
                        halfWidth: halfWidth,
                        // B：widthM = 實測跨度，禁止
                        // halfWidth×2 安全直徑冒充。
                        widthM: cached.measuredWidthM.map {
                            min(max($0, 0.05), 12.0)
                        },
                        ttc: distNow / max(abs(cached.rate), 0.6),
                        ttcIsMeasured: cached.rate > 0.3,
                        widthTruncated: cached.widthTruncated,
                        provisional: cached.provisional,
                        distIsUpperBound: false,
                        latUncertainty: 0.15 + distNow
                            * (depthMap.scaleCalibrated
                               ? 0.06 : 0.18),
                        blocksAhead: cached.blocksAhead,
                        maxCautionOnly: cached.maxCautionOnly,
                        coastUncertain: rotated == nil,
                        latLoOff: cachedOffsets?.loOff,
                        latHiOff: cachedOffsets?.hiOff))
                }
            }
        } else {
            // 無新鮮深度圖（退避/過期/深度關閉）：快取清掉；
            // 確認軌跡保留至年齡過濾（2.5 秒）自然過期，已確認
            // 未知物由下方 coasting 短窗沿用，不一幀消失
            // （P1-13）。注意：有圖但預檢不可評估時不進此分支
            // （上方 if 條件含 depthGeo/depthPose，圖在但姿態
            // 不可評估時快取/軌跡保留，見 [] 語意預檢）。
            // 過期/無圖不消失（P0-5）：轉 coasting 短窗
            // 沿用；unknownScannedCaptureT 不重置 -1，防
            // 同圖日後重掃灌確認。
            convertCachedToCoast()
        }
        // 未知 coasting 發出（P1-13）：未過期、未被已知偵測或
        // 本圖未知覆蓋者，以實測速率外推、等級遲滯沿用。
        let coastNow = Date().timeIntervalSince1970
        unknownCoast.removeAll { coastNow > $0.until }
        for (i, coast) in unknownCoast.enumerated() {
            let age = max(0, coastNow - coast.t)
            // 同快取段：rate<0 首圖先驗以 |rate|×圖齡補償，
            // rate≥0 實測（靜止≈0 不壓近）；60% 封頂。
            let comp = min(abs(coast.rate) * age,
                           coast.dist * 0.6)
            // 無法旋轉作廢 lat（nil＋coastUncertain 擋
            // 方向），不回未旋轉原值（P0）；被已知覆蓋
            // 移除時區間併入覆蓋者車道阻擋，不整根吞。
            let rotated = yawRotated(dist: coast.dist,
                                     lat: coast.lat,
                                     fromYaw: coast.yaw,
                                     toYaw: snap.yaw)
            let distNow = max(0.2,
                              (rotated?.dist ?? coast.dist) - comp)
            let latNow = rotated?.lat
            let coastHalfWidth = coast.halfWidth + age * 0.3
                + distNow * 0.14 + (rotated == nil ? 0.6 : 0)
            let coastOffsets = yawRotatedOffsets(
                dist: coast.dist, lat: coast.lat,
                latLoOff: coast.latLoOff,
                latHiOff: coast.latHiOff,
                fromYaw: coast.yaw, toYaw: snap.yaw)
            let duplicated = latNow.map {
                mergeCoveredUnknown(
                    latNow: $0, halfWidth: coastHalfWidth,
                    distNow: distNow,
                    latLoOff: coastOffsets?.loOff,
                    latHiOff: coastOffsets?.hiOff)
            } ?? false
            guard !duplicated else { continue }
            let inCorridor = latNow.map { lat in
                if let coastOffsets {
                    return lat + coastOffsets.hiOff >= -GroundGeometry.corridorHalfWidthM
                        && lat + coastOffsets.loOff <= GroundGeometry.corridorHalfWidthM
                }
                return abs(lat) <= GroundGeometry.corridorHalfWidthM + coastHalfWidth
            } ?? true
            // coasting 折減誠實：未知層恆以未校準深度折減計
            // （無圖可查 scaleCalibrated 時不假設已校準）。
            let levelFactor = 0.70
            // coasting 沿用實測 rate/TTC 定等級：快速接近
            // 者漏掃一圖不可因 ttc:nil 掉回 clear 沉默。
            var level = Self.levelFor(
                dist: distNow * levelFactor,
                inCorridor: inCorridor,
                ttc: coast.rate > 0.3
                    ? distNow / coast.rate : nil,
                closing: coast.rate, hot: snap.hot)
            let prevLevel = WarningLevel(rawValue: coast.levelRaw)
                ?? .clear
            if inCorridor {
                let eff = distNow * levelFactor
                if prevLevel == .danger, eff < 1.5,
                   level < .danger { level = .danger }
                else if prevLevel >= .caution, eff < 2.9,
                        level == .clear { level = .caution }
                if prevLevel > level, age <= 0.9 { level = prevLevel }
            }
            if coast.maxCautionOnly, level > .caution {
                level = .caution
            }
            result.append(Obstacle(
                id: "unknown-coast-\(i)", label: "未知障礙",
                superClass: .unknown,
                dist: distNow, lat: latNow,
                bearing: latNow.map {
                    atan2($0, distNow) * 180 / .pi
                } ?? 0,
                level: level, inCorridor: inCorridor,
                tooClose: distNow < 0.8, depthUnknown: true,
                distText: Self.fmtDist(distNow,
                                       tooClose: distNow < 0.8),
                distRangeText: Self.fmtRange(
                    distNow, tooClose: distNow < 0.8,
                    geo: geo, calibrated: false),
                ttcText: "",
                srcText: rotated == nil
                    ? "未知障礙短暫未更新，轉向後橫向位置無法確認，不給閃避方向"
                    : coast.rate > 0.3
                    ? "未知障礙短暫未更新，距離以實測速率外推"
                    : "未知障礙短暫未更新，無實測接近速率，不給閃避方向",
                halfWidth: coastHalfWidth,
                // B：widthM = 實測跨度，禁止
                // halfWidth×2 安全直徑冒充。
                widthM: coast.measuredWidthM.map {
                    min(max($0, 0.05), 12.0)
                },
                ttc: distNow / max(abs(coast.rate), 0.6),
                ttcIsMeasured: coast.rate > 0.3,
                widthTruncated: coast.widthTruncated,
                provisional: false, distIsUpperBound: false,
                latUncertainty: 0.2 + age * 0.3
                    + distNow * 0.18,
                blocksAhead: coast.blocksAhead,
                maxCautionOnly: coast.maxCautionOnly,
                // 無實測接近速率、或轉向後無法旋轉的未知
                // coasting 不可單獨產生閃避方向（只警告，
                // publish 強制 stop）。
                coastUncertain: coast.rate <= 0.3
                    || rotated == nil,
                latLoOff: coastOffsets?.loOff,
                latHiOff: coastOffsets?.hiOff))
        }

        // 掃描飽和隨快取保存（P0）：未掃描新圖的幀（同圖
        // 沿用快取/深度過期轉 coast）仍標飽和擋方向，
        // 至可評估新掃描未飽和才清，不一幀後假淨空。
        if unknownScanSaturated { obstacleSaturated = true }

        frameTimes.append(now)
        frameTimes.removeAll { now - $0 > 2 }
        // fps 以實際時間跨度計（第4輪A P1-5）：舊版 count/2
        // 在啟動首秒系統性低估（1 幀=0.5fps）誤觸「辨識速度
        // 過慢」降級；跨度法首幀無資料給 0 由 publish 降級，
        // 2 幀起即反映真實間隔。
        let fpsNow: Double = {
            guard frameTimes.count >= 2,
                  let first = frameTimes.first,
                  now > first, now.isFinite, first.isFinite
            else { return 0 }
            let fps = Double(frameTimes.count - 1) / (now - first)
            // fps NaN/inf fail-closed 回 0，publish 以
            // 「辨識速度過慢」降級，不可 NaN 比較恆
            // false 靜默給綠。
            return fps.isFinite && fps >= 0 ? fps : 0
        }()
        // depthFresh 語意拆分（P0-4）：有圖≠未過期≠已掃描
        // 可評估。publish 以 captureT 當下重驗年齡、以
        // scanEvaluable/scanned 判未知層是否真的看過。
        let depthFresh = depthHasMap
            && (depthMap?.isFresh(
                now: Date().timeIntervalSince1970) ?? false)
        let qualityIssue = Self.imageQualityIssue(buffer)
        let blind = blindM ?? 99
        // P0 #6：有效傾角上限由盲區反推（與本幀 geo 同源），供降級提示。
        let maxTiltDeg = geo.maxTiltDeg(blindLimitM: GroundGeometry.dangerDistM)
        // 未校準降級（幾何＋深度尺度）：任一未校準都不可支撐 clear。
        // 目前無捲尺校準流程，兩者恆未校準 → 恆常 degraded、永不
        // 給綠，這是誠實狀態不是 bug；只降級不擋警告，caution/
        // danger 照常觸發（見 publish）。深度未啟用/無新鮮圖時
        // 不疊深度校準原因（已有各自降級文案）。
        var calibrationReasons: [String] = []
        if let reason = geo.degradedReason { calibrationReasons.append(reason) }
        if snap.depthOn, let reason = depthMap?.degradedReason {
            calibrationReasons.append(reason)
        } else if snap.depthOn, depthMap == nil,
                  let loaded = depth.loadedBackend,
                  let reason = loaded.relativeAnchoredDegradedReason {
            // 無 DepthMap（錨定失敗/退避/過熱暫停）時相對
            // 後端的永遠降級理由仍須帶實際後端名呈現，
            // 不可只剩泛稱「深度更新中」讓使用者不知是哪
            // 個後端在跑/失敗。metric 無圖不疊校準理由
            // （publish 已有未更新降級，校準狀態看圖）。
            calibrationReasons.append(reason)
        }
        let final = result
        let sideWallsNow = depthFresh ? sideWallSmoothed
            : SideWallDetector.Pair()
        // 分段計時聚合（5 秒一筆，見 recordFrameTiming）：
        // 總含融合/publish 前全部工作，detect/scan/側牆
        // 為子段；只記帳，不影響本幀任何判定。
        // epoch 已被自癒放棄者不計（聚合變數只在現行
        // inferenceQueue 存取，防舊 queue 晚返回競寫）。
        if isCurrentInferenceEpoch(epoch) {
            recordFrameTiming(
                total: ProcessInfo.processInfo.systemUptime
                    - timingFrameStart,
                detect: timingDetect, scan: timingScan,
                sideWall: timingSideWall)
        }
        // 警告發布（含聲震派送）以 userInitiated 排入
        // MainActor；road 的 MainActor 工作一律 utility
        // （第28項），display-only 不與警告同優先級排隊。
        Task(priority: .userInitiated) { @MainActor in
            // 融合期間成對換版已開始/完成：舊世代結果不
            // publish，誠實暫停等新版第一幀。
            let swapAtPublish = self.currentModelSwapState()
            guard !swapAtPublish.swapping,
                  swapAtPublish.generation == swapGeneration else {
                if self.currentGeneration() == frame.generation,
                   self.isRunning {
                    self.applyNotReady("模型切換中，警告暫停")
                }
                return
            }
            // 傾角/roll/gyro 不傳快照值：publish 以當下值重驗（P0 #7），
            // 推論期間傾出範圍不可用舊傾角發布 clear。
            self.publish(obstacles: final, frame: frame,
                         depthFresh: depthFresh, blind: blind,
                         maxTiltDeg: maxTiltDeg,
                         fpsNow: fpsNow, qualityIssue: qualityIssue,
                         calibrationReasons: calibrationReasons,
                         depthCaptureT: depthMap?.captureT,
                         depthScanEvaluable: depthScanEvaluable,
                         depthScanned: depthScannedCaptureT != nil,
                         obstacleSaturated: obstacleSaturated,
                         laneBlockedLeft: unknownLaneUnevaluableLeft,
                         laneBlockedRight: unknownLaneUnevaluableRight,
                         sidePlaneBlockedLeft:
                             unknownSidePlaneBlockedLeft,
                         sidePlaneBlockedRight:
                             unknownSidePlaneBlockedRight,
                         dropOffUnevaluable: unknownDropOffUnevaluable,
                         coverageBands: unknownCoverageBands,
                         maxContinuousUnknownM:
                             unknownMaxContinuousUnknownM,
                         maxContinuousUnknownLane:
                             unknownMaxContinuousUnknownLane,
                         rejectedWideLaneBlock:
                             unknownRejectedWideLaneBlock,
                         depthSaturatedNear:
                             unknownSaturatedNear,
                         frameTilt: snap.tilt, frameRoll: snap.roll,
                         frameYaw: snap.yaw,
                         frameYawRate: snap.yawRate,
                         yawMeasured: snap.yaw != nil,
                         swapGeneration: swapGeneration,
                         sideWalls: sideWallsNow)
        }
    }

    /// processFrame 分段計時聚合 log（v1.54）：完整幀
    /// 總/detect/scan/側牆 avgMs 每 5 秒一筆，格式沿用
    /// depth fps stats 慣例（key=value 單行）。雙通道：
    /// Self.log（OSLog）＋ WebDiagnostics（診斷面板/
    /// 匯出可見，真機複製回報看得到；depth fps stats
    /// 原只進 OSLog 匯出看不到，一併補上）。只在
    /// inferenceQueue 呼叫，聚合變數無鎖。scan/側牆
    /// avg 以各自執行幀數為分母（scanN/sideWallN），
    /// 未執行窗內回 -1 不冒充 0ms。
    private nonisolated func recordFrameTiming(
        total: TimeInterval, detect: TimeInterval,
        scan: TimeInterval?, sideWall: TimeInterval?) {
        let now = ProcessInfo.processInfo.systemUptime
        if frameTimingWindowStart == 0 {
            frameTimingWindowStart = now
        }
        frameTimingCount += 1
        frameTimingTotalSum += max(total, 0)
        frameTimingDetectSum += max(detect, 0)
        if let scan {
            frameTimingScanCount += 1
            frameTimingScanSum += max(scan, 0)
        }
        if let sideWall {
            frameTimingSideWallCount += 1
            frameTimingSideWallSum += max(sideWall, 0)
        }
        guard now - frameTimingWindowStart >= 5 else { return }
        let n = frameTimingCount
        let window = now - frameTimingWindowStart
        func avgMs(_ sum: TimeInterval, _ count: Int) -> String {
            count > 0
                ? String(format: "%.1f",
                         sum / Double(count) * 1000)
                : "-1"
        }
        let line = "processFrame timing stats"
            + " n=\(n)"
            + " actualFps="
            + String(format: "%.1f",
                     Double(n) / max(window, 0.001))
            + " totalAvgMs=" + avgMs(frameTimingTotalSum, n)
            + " detectAvgMs=" + avgMs(frameTimingDetectSum, n)
            + " scanAvgMs="
            + avgMs(frameTimingScanSum, frameTimingScanCount)
            + " scanN=\(frameTimingScanCount)"
            + " sideWallAvgMs="
            + avgMs(frameTimingSideWallSum,
                    frameTimingSideWallCount)
            + " sideWallN=\(frameTimingSideWallCount)"
            + " thermal="
            + "\(ProcessInfo.processInfo.thermalState.rawValue)"
        Self.log.info("\(line, privacy: .public)")
        Task { @MainActor in
            WebDiagnostics.shared.log(line)
        }
        frameTimingCount = 0
        frameTimingTotalSum = 0
        frameTimingDetectSum = 0
        frameTimingScanCount = 0
        frameTimingScanSum = 0
        frameTimingSideWallCount = 0
        frameTimingSideWallSum = 0
        frameTimingWindowStart = now
    }

    /// 上一張成功深度圖（擷取後 1.2 秒內才回傳，否則視為無深度）。
    /// 以 DepthMap.isFresh 判定（captureT 圖齡，含未來時間戳防護）：
    /// 舊版 2.5 秒，步行 1.4m/s 已移動 3.5m，舊圖距離進融合會
    /// 系統性高估剩餘距離。推論耗時造成的短暫無深度空窗屬誠實
    /// 降級，不放寬新鮮度掩蓋。
    private nonisolated func freshDepthSnapshot(
        now: TimeInterval) -> DepthMapSnapshot? {
        depthLock.lock(); defer { depthLock.unlock() }
        // 換版後舊版深度圖不得融合：圖的 modelVersion
        // 須與現行深度模型一致（begin/endModelSwap 亦
        // 清快照，此為在途寫回的第二道閘門）。
        guard !currentModelSwapState().swapping,
              let snapshot = lastDepthSnapshot,
              snapshot.map.modelVersion == depth.modelVersion,
              snapshot.map.isFresh(now: now) else { return nil }
        return snapshot
    }

    /// 現行深度後端是否走 GPU（v1.54 背景閘門判定）：
    /// 以 loadedBackend.preferredComputeUnits 為準——
    /// v1.54 深度回 ANE、DP2-S 可能留 GPU，preferred
    /// 即實際嘗試值（退路只有 cpuOnly，實際永不比
    /// preferred 多用 GPU；cpuOnly 退路時本判定保守
    /// 擋背景排程，誠實降級不假安全）。未載入回 false
    /// （depth.isReady 把關在前，不排程）。
    /// 整合需求：DepthEstimator 若新增實際載入 units
    /// 存取器（loadedComputeUnits），改讀實際值。
    private nonisolated func depthBackendUsesGPU() -> Bool {
        depth.loadedBackend?.preferredComputeUnits
            == .cpuAndGPU
    }

    /// P0 #4：深度到期才在 depthQueue 非同步跑一張，永遠不擋偵測。
    /// 成功：下次擷取間隔 = 1/depthTargetFps（熱更新可調，
    /// 預設 20fps，Howard 2026-12-21 訂定），過熱不降速
    /// （同日確認）。實際 fps 受單張在飛
    /// 與推論耗時封頂（推論 100ms 實際約 10fps），相位鎖定
    /// 到期時刻避免 30fps 供幀格點量化掉目標；慢成功
    /// （>0.5s/相對後端 >0.9s）仍指數退避保護偵測 ANE
    /// 預算；失敗計數歸零。
    /// 失敗：指數退避 1.2→2.4→4.8→9.6→19.2→30 秒（上限），
    /// 以推論完成時間起算；退避期間深度圖過期，publish 誠實降級。
    /// 相對後端（V2/DA3-Small）專屬：504 推論＋地面錨定
    /// 常態耗時高於 metric，慢成功門檻放寬（0.5→0.9 秒，
    /// 仍須到達未過期）且退避上限縮短（30→4 秒、起跳
    /// 0.6 秒），避免常態慢成功被當失敗指數退避餓死、
    /// 相對深度永遠無新圖。過熱不暫停（Howard 確認）。
    /// 同時只允許一張實際在飛（depthPhysicalInFlight 硬上限
    /// 1）；stop/restart（generation 變更）後在途結果丟棄，
    /// 不把舊 session 的深度圖帶進新 session。
    private nonisolated func scheduleDepthIfDue(
        buffer: CVPixelBuffer, now: TimeInterval,
        scale: Double, scaleCalibrated: Bool,
        scaleCalibratedModelVersion: String?,
        targetFps: Double,
        pose: DepthCapturePose, generation: Int) {
        // 成對換版中不排深度：舊版在途結果會被作廢，
        // 排了也只是浪費推論與混搭風險。
        guard !currentModelSwapState().swapping else { return }
        // 過熱不降速/不暫停（Howard 2026-12-21 確認）：
        // thermal critical 亦照常排深度（含相對/DepthPro
        // 後端）；系統硬體節流的實際下跌由實時 fps 顯示。
        // PiP 背景 GPU 深度閘門（v1.54）：背景且後端走
        // GPU 不排深度，不推進 nextDepthAttemptAt/失敗
        // 計數（不是失敗、不退避），回前景第一幀即到期
        // 自動恢復。ANE/CPU 後端背景照常排。期間深度圖
        // 1.2 秒後過期，publish 誠實降級＋擋方向。
        if currentSettingsSnapshot().appInBackground,
           depthBackendUsesGPU() {
            return
        }
        depthLock.lock()
        // 在途逾時作廢（第4輪A P1-12 修訂）：推論卡死超過
        // 10 秒，序號遞增作廢其結果（晚完成不覆寫快照/退避、
        // 不清新嘗試旗標）。但 CoreML prediction 無法取消，
        // 舊版此時直接放行新嘗試，concurrent queue 每 10 秒
        // 疊一張卡死 prediction 無界累積（各持約 3.7MB
        // buffer）。改為物理上限把關：舊的未返回前不派新
        // 工，深度圖過期由 publish 誠實降級、偵測照常；舊
        // 的一旦返回，下一幀即可重新排深度（自癒）。
        let wallNow = Date().timeIntervalSince1970
        if depthInFlight, wallNow - depthInFlightSince > 10 {
            depthInFlight = false
            depthAttemptID += 1   // 作廢卡死嘗試的晚完成結果
            Self.log.error("depth estimate in flight over 10 s; result abandoned, waiting for it to return before next attempt (no stacking)")
        }
        guard !depthInFlight, depthPhysicalInFlight == 0,
              now >= nextDepthAttemptAt else {
            depthLock.unlock(); return
        }
        // 相位鎖定基準：本次到期時刻（nextDepthAttemptAt
        // 原值）。完成後下次到期 = dueAt + interval 而非
        // captureNow + interval，否則 30fps 供幀格點下
        // 20fps 目標會被量化成 15fps（0/66/133ms…）。
        let dueAt = nextDepthAttemptAt
        depthInFlight = true
        depthInFlightSince = wallNow
        depthPhysicalInFlight += 1
        depthAttemptID += 1
        let attemptID = depthAttemptID
        depthLock.unlock()
        depthQueue.async { [weak self] in
            guard let self else { return }
            // 設定快照經 applyScaleSetting 寫入：不可用
            // depth.scale = scale，那條路帶不了校準宣稱。
            // 換模型失效：宣稱綁的 identity 與目前模型不符
            // 時，舊模型擬合的倍率本身也不套用到新模型
            // （舊版只擋宣稱、倍率照套），以 1.0 未校準排
            // 程，待對新模型重新校準。無宣稱的手動倍率
            // 不受此閘門（使用者設定，仍標未校準）。
            let modelMismatch = scaleCalibrated
                && scaleCalibratedModelVersion
                    != self.depth.modelVersion
            self.depth.applyScaleSetting(
                modelMismatch ? 1.0 : scale,
                calibrated: scaleCalibrated && !modelMismatch,
                calibratedModelVersion: scaleCalibratedModelVersion)
            // 擷取姿態隨圖保存（第5輪整合）：poseMismatch
            // 檢查以此核對，姿態配錯的圖回 unevaluable。
            let geo = pose.geometry
            let map = self.depth.estimate(
                pixelBuffer: buffer, captureT: now,
                poseTiltDeg: pose.tiltDeg,
                poseRollDeg: pose.rollDeg,
                focalPxStream: geo.focalPxStreamIfEvaluable,
                groundZ: { u, v in
                    geo.expectedGroundZ(
                        vBottom: v, tiltDeg: pose.tiltDeg,
                        uCenter: u, rollDeg: pose.rollDeg)
                })
            let finishedAt = Date().timeIntervalSince1970
            self.depthLock.lock()
            // 物理返回必回收計數（無論結果是否被作廢）：
            // 這是下一張深度可派工的唯一放行條件。
            if self.depthPhysicalInFlight > 0 {
                self.depthPhysicalInFlight -= 1
            }
            // 序號裁決（P1-12）：已被逾時作廢/stop 作廢者，
            // 晚完成直接丟棄，不清新嘗試的 inFlight、不覆寫
            // 快照/退避（nextDepthAttemptAt 不被推遲，返回後
            // 下一幀即可重排）。
            guard attemptID == self.depthAttemptID else {
                self.depthLock.unlock(); return
            }
            self.depthInFlight = false
            guard generation == self.currentGeneration() else {
                self.depthLock.unlock(); return
            }
            // 換版期間/換版後完成的舊版深度圖不寫回快照。
            if let map,
               self.currentModelSwapState().swapping
                || map.modelVersion != self.depth.modelVersion {
                self.depthLock.unlock(); return
            }
            if let map {
                // 實時深度 fps 記錄（模型完成即計，含慢成功；
                // 失敗不計，fps 掉落誠實反映）。
                self.depthCompletionTimes.append(finishedAt)
                self.depthCompletionTimes.removeAll {
                    finishedAt - $0 > 2
                }
                // 慢成功退避（偵測優先）：推論耗時超門檻
                // 或到達即過期（圖齡 >1.2 秒新鮮窗）視同
                // 失敗退避——慢深度背靠背連跑會與偵測搶
                // ANE/熱預算，偵測 1.2 秒未更新。仍新鮮的
                // 慢圖照存供融合（不浪費），過期圖不存、
                // 不重置失敗計數。相對後端門檻放寬至
                // 0.9 秒、退避上限 4 秒（見函式註解），
                // 常態 0.5–0.9 秒的 DA3 成功走正常間隔，
                // 不被指數退避餓死。
                // 重後端（相對錨定/DepthPro2-B）慢成功
                // 門檻放寬，避免常態推論被退避餓死。
                let isRelative = map.backend.isRelativeAnchored
                    || map.backend.isMetricInverseDepth
                let slowThreshold = isRelative ? 0.9 : 0.5
                let duration = finishedAt - now
                let expiredOnArrival = !map.isFresh(now: finishedAt)
                if duration > slowThreshold || expiredOnArrival {
                    if !expiredOnArrival {
                        self.lastDepthSnapshot = DepthMapSnapshot(
                            map: map, pose: pose)
                    }
                    self.depthFailures += 1
                    let delay = isRelative
                        ? min(4.0, 0.6 * pow(2.0,
                            Double(min(self.depthFailures - 1, 3))))
                        : min(30.0, 1.2 * pow(2.0,
                            Double(min(self.depthFailures - 1, 5))))
                    self.nextDepthAttemptAt = finishedAt + delay
                    let failures = self.depthFailures
                    self.depthLock.unlock()
                    Self.log.error("depth estimate slow success (\(duration) s, expired=\(expiredOnArrival), \(failures) consecutive slow/failed), backing off \(delay) s; detection priority")
                } else {
                    self.lastDepthSnapshot = DepthMapSnapshot(
                        map: map, pose: pose)
                    self.depthFailures = 0
                    // 目標 fps（熱更新 depthTargetFps，預設
                    // 20）；過熱不降速（Howard 2026-12-21
                    // 確認），thermalState 不封頂。實際 fps
                    // 受單張在飛與推論耗時封頂：推論 100ms
                    // 實際約 10fps，不假裝達到目標。
                    let target = targetFps.isFinite
                        ? min(max(targetFps, 1), 20) : 20
                    let captureInterval: TimeInterval = 1.0 / target
                    let finishGap: TimeInterval = 0
                    self.nextDepthAttemptAt = max(
                        dueAt + captureInterval,
                        finishedAt + finishGap)
                    // 實際 fps/耗時聚合 log（每 5 秒一筆）：
                    // 真機驗 20fps 是否達成、熱降載何時介入。
                    self.depthCompletionCount += 1
                    self.depthDurationSum += duration
                    if finishedAt - self.depthStatsWindowStart >= 5 {
                        let n = self.depthCompletionCount
                        let window = finishedAt
                            - self.depthStatsWindowStart
                        let line = "depth fps stats"
                            + " actualFps="
                            + String(format: "%.1f",
                                     Double(n) / max(window, 0.001))
                            + " avgMs="
                            + String(format: "%.0f",
                                     self.depthDurationSum
                                         / Double(max(n, 1)) * 1000)
                            + " targetFps=\(Int(target))"
                            + " thermal="
                            + "\(ProcessInfo.processInfo.thermalState.rawValue)"
                        Self.log.info("\(line, privacy: .public)")
                        // 匯出可見（v1.54）：原只進 OSLog，
                        // 診斷面板/複製回報看不到深度 fps。
                        Task { @MainActor in
                            WebDiagnostics.shared.log(line)
                        }
                        self.depthCompletionCount = 0
                        self.depthDurationSum = 0
                        self.depthStatsWindowStart = finishedAt
                    }
                    self.depthLock.unlock()
                }
            } else {
                self.depthFailures += 1
                // 相對後端失敗（錨定失敗多為場景因素）退避
                // 上限同縮短至 4 秒，場景一變即可恢復，
                // 不被 30 秒退避餓死。
                let isRelative = self.depth.loadedBackend?
                    .isRelativeAnchored == true
                    || self.depth.loadedBackend?
                        .isMetricInverseDepth == true
                let delay = isRelative
                    ? min(4.0, 0.6 * pow(2.0,
                        Double(min(self.depthFailures - 1, 3))))
                    : min(30.0, 1.2 * pow(2.0,
                        Double(min(self.depthFailures - 1, 5))))
                self.nextDepthAttemptAt = finishedAt + delay
                let failures = self.depthFailures
                self.depthLock.unlock()
                Self.log.error("depth estimate failed (\(failures) consecutive), backing off \(delay) s; detection continues without depth")
            }
        }
    }

    /// P0 畫面品質閘門：抽樣 BGRA 亮度，太暗/過曝回降級原因。
    /// 夜間/遮鏡頭時偵測回空不代表前方安全。
    private nonisolated static func imageQualityIssue(_ buffer: CVPixelBuffer) -> String? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            return "畫面格式異常"
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return "畫面讀取失敗" }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0 else { return "畫面讀取失敗" }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0.0, dark = 0, bright = 0, n = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let i = y * rowBytes + x * 4
                let lum = 0.114 * Double(ptr[i]) + 0.587 * Double(ptr[i + 1])
                    + 0.299 * Double(ptr[i + 2])
                sum += lum; n += 1
                if lum < 16 { dark += 1 }
                if lum > 245 { bright += 1 }
                x += 16
            }
            y += 16
        }
        guard n > 0 else { return "畫面讀取失敗" }
        let mean = sum / Double(n)
        // 局部遮擋（P1）：整體亮度正常但中央/下方區塊幾乎全黑
        // 或全白（手指/口袋邊緣遮住走廊），偵測等於半盲。
        // 以 3×3 分區重算暗/亮比例（沿用抽樣步距）。
        var zoneDark = [Int](repeating: 0, count: 9)
        var zoneBright = [Int](repeating: 0, count: 9)
        var zoneN = [Int](repeating: 0, count: 9)
        var yy = 0
        while yy < h {
            var xx = 0
            while xx < w {
                let i = yy * rowBytes + xx * 4
                let lum = 0.114 * Double(ptr[i]) + 0.587 * Double(ptr[i + 1])
                    + 0.299 * Double(ptr[i + 2])
                let zone = min(yy * 3 / max(h, 1), 2) * 3
                    + min(xx * 3 / max(w, 1), 2)
                zoneN[zone] += 1
                if lum < 16 { zoneDark[zone] += 1 }
                if lum > 245 { zoneBright[zone] += 1 }
                xx += 16
            }
            yy += 16
        }
        for zone in [4, 6, 7, 8] where zoneN[zone] > 20 {
            if Double(zoneDark[zone]) / Double(zoneN[zone]) > 0.9 {
                return "畫面局部被遮擋，辨識不可靠"
            }
            if Double(zoneBright[zone]) / Double(zoneN[zone]) > 0.9 {
                return "畫面局部過曝，辨識不可靠"
            }
        }
        if mean < 18 || Double(dark) / Double(n) > 0.85 { return "畫面太暗，辨識不可靠" }
        if mean > 235 || Double(bright) / Double(n) > 0.7 { return "畫面過曝，辨識不可靠" }
        return nil
    }

    /// danger：dist<dangerDistM（1.2m）或實測接近 TTC<dangerTtcSeconds（熱參數；靜止不假接近）；
    /// 框底裁切/貼臉的等級下限在 processFrame 另行套用（P0 #6）。
    /// caution：dist≤2.5m 或 TTC<cautionTtcSeconds（熱參數）或 4.5m 內實測接近中。
    /// 未知障礙（深度層）與已知障礙同一套門檻、等級不壓頂：
    /// 舊版把未知 danger 壓回 caution，柱子 <1.2m 也只給黃色，
    /// 而柱子正是 COCO 認不出、只能靠深度層的那一類。
    private nonisolated static func levelFor(dist: Double?, inCorridor: Bool,
                                             ttc: Double?, closing: Double,
                                             hot: HotParameters = HotParameters())
        -> WarningLevel {
        guard let dist, dist.isFinite else {
            return inCorridor ? .caution : .clear
        }
        var level: WarningLevel = .clear
        if dist < GroundGeometry.dangerDistM
            || (ttc ?? 99) < hot.dangerTtcSeconds {
            level = .danger
        } else if dist <= 2.5 || (ttc ?? 99) < hot.cautionTtcSeconds
                    || (dist <= 4.5 && closing > 0.3) {
            level = .caution
        }
        if !inCorridor {
            if level == .danger { level = .caution }
            else if level == .caution, dist > 2,
                    (ttc ?? 99) >= hot.cautionTtcSeconds { level = .clear }
        }
        return level
    }

    /// 冷啟動等級（網頁 v24 gradeObstacle cold 分支原語意）：
    /// 無歷史時以距離本身判定——走廊內 ≤1.2m danger、≤4.5m
    /// caution；面積成長推得 growthTtc=2/growth<dangerTtc
    /// 且 ≤3.5m 時走廊內 danger；growth>0.35 且 ≤6.5m
    /// caution；≤6.5m 且 growing/正前方（|bearing|<10°）/
    /// 非靜態 caution。走廊外 danger 壓 caution，caution
    /// 且 >2.5m 壓 clear（原生無 entering，側向切入待其
    /// 進走廊或歷史成熟後由 levelFor 判定，不假警告）。
    /// dist 用原始距離（v24 門檻語意）；不確定性折減已在
    /// levelFor 的 effDist 計入，兩者取 max 不重複折減。
    /// 快速車輛放寬（cold/provisional TTC 遲警修復）：
    /// 車輛速度可達步速數倍，3.5m danger 距離上限與
    /// 6.5m caution 上限使 8m/s 車在 7–10m（真 TTC
    /// 0.9–1.25s）cold 期間只有 caution 甚至 clear，
    /// 等實測 TTC 成熟已逼近。車輛改：growthTtc<dangerTtc
    /// 不設距離上限（至追蹤上限 10m）即 danger；
    /// growthTtc<cautionTtc×1.5 即 caution（不設 6.5m
    /// 上限）；走廊內車輛 ≤10m cold 期間至少 caution
    /// （首幀 provisional 無成長證據亦然，歷史成熟後
    /// 由 levelFor 實測接手、靜止車隨即降回，不假綠
    /// 也不長期假警告）；走廊外快速車輛（growthTtc
    /// <cautionTtc）保留 caution 不壓 clear，側向切入
    /// 不沉默。danger 門檻仍用 hot 設定值，不憑先驗
    /// 造 danger。
    private nonisolated static func coldLevel(
        dist: Double?, inCorridor: Bool, bearing: Double,
        superClass: SuperClass, areaGrowth: Double,
        growing: Bool, hot: HotParameters = HotParameters())
        -> WarningLevel {
        guard let dist, dist.isFinite else {
            return inCorridor ? .caution : .clear
        }
        let growthTtc: Double? = areaGrowth > 0.2
            ? 2 / areaGrowth : nil
        let isVehicle = superClass == .vehicle
        var level: WarningLevel = .clear
        if inCorridor, (dist <= GroundGeometry.dangerDistM
            || (growthTtc != nil
                && growthTtc! < hot.dangerTtcSeconds
                && dist <= (isVehicle
                    ? TrackingConfig.maxDistanceM : 3.5))) {
            level = .danger
        } else if inCorridor, dist <= 4.5 {
            level = .caution
        } else if isVehicle, inCorridor,
                  dist <= TrackingConfig.maxDistanceM {
            // 走廊內車輛 cold/provisional 至少 caution
            // （含首幀無成長證據）：快速車不等歷史成熟
            // 才出聲；成熟後 levelFor 接手。
            level = .caution
        } else if isVehicle, growthTtc != nil,
                  growthTtc! < hot.cautionTtcSeconds * 1.5,
                  dist <= TrackingConfig.maxDistanceM {
            level = .caution
        } else if areaGrowth > 0.35, dist <= 6.5 {
            level = .caution
        } else if dist <= 6.5,
                  growing || abs(bearing) < 10
                    || superClass != .static {
            level = .caution
        }
        if !inCorridor {
            if level == .danger { level = .caution }
            else if level == .caution, dist > 2.5 {
                // 走廊外快速車輛保留 caution（側向切入
                // 不沉默）；其餘照舊壓 clear。
                let fastVehicle = isVehicle
                    && (growthTtc.map {
                        $0 < hot.cautionTtcSeconds
                    } ?? false)
                if !fastVehicle { level = .clear }
            }
        }
        return level
    }

    /// cold 距離粗桶（v24）：歷史不足以支撐精確數字時
    /// 只給桶，不給假精確區間。
    private nonisolated static func fmtColdDist(
        _ d: Double?, tooClose: Bool) -> String {
        if tooClose { return "太近" }
        guard let d, d.isFinite else { return "距離未知" }
        if d < 1.5 { return "很近" }
        if d < 3 { return "約2–3公尺" }
        if d < 5 { return "約3–5公尺" }
        return "較遠"
    }

    /// 框底接觸參數（類別先驗，供 bottomEdgeEstimate）：
    /// span = 接觸段佔框寬比例（行人腳點 0.25、車輪/家具
    /// 底邊線接觸 1.0）；maxH = 類別合理高度上限（反推
    /// 框頂高度超過即框底可能非接地）；minRatio = 行人
    /// 像素高寬比下限（下半身被遮變矮胖）。fineLabel
    /// 不明時給寬鬆上限，不誤殺真高物。
    private nonisolated static func bottomContactParams(
        _ det: Detection
    ) -> (span: Double, maxHeightM: Double?, minRatio: Double?) {
        switch det.superClass {
        case .person:
            return (0.25, 2.15, 1.9)
        case .vehicle:
            switch det.fineLabel.lowercased() {
            case "car": return (1.0, 1.95, nil)
            case "motorcycle": return (1.0, 1.7, nil)
            case "bicycle": return (1.0, 1.9, nil)
            case "bus", "truck": return (1.0, 3.6, nil)
            case "train": return (1.0, 4.0, nil)
            default: return (1.0, 3.6, nil)
            }
        case .static:
            switch det.fineLabel.lowercased() {
            case "chair", "bench", "couch", "dining table",
                 "bed", "toilet", "suitcase":
                return (1.0, 1.4, nil)
            case "fire hydrant", "parking meter", "dog", "cat":
                return (1.0, 1.3, nil)
            case "potted plant", "refrigerator", "horse",
                 "cow", "zebra", "bear":
                return (1.0, 2.4, nil)
            case "elephant", "giraffe":
                return (1.0, 5.5, nil)
            default:
                return (1.0, 2.6, nil)
            }
        case .unknown:
            return (0.5, nil, nil)
        }
    }

    private nonisolated static func label(of sc: SuperClass) -> String {
        switch sc {
        case .vehicle: return "車輛"
        case .person: return "行人"
        case .static: return "障礙物"
        case .unknown: return "未知障礙"
        }
    }

    private nonisolated static func fmtDist(_ d: Double?, tooClose: Bool) -> String {
        if tooClose { return "太近" }
        guard let d, d.isFinite else { return "距離未知" }
        if d > 6 { return "6公尺以上" }
        if d >= 4 { return "約\(String(format: "%.1f", (d * 2).rounded() / 2))公尺" }
        return "約\(String(format: "%.1f", d))公尺"
    }

    /// 顯示區間走 Geometry.displayRange（單一來源）：已校準
    /// ±max(0.4m, 25%)，含未校準深度成分時放寬到未校準誤差
    /// 上界（46%），不可用窄區間冒充未校準深度的精確度。
    private nonisolated static func fmtRange(_ d: Double?, tooClose: Bool,
                                             geo: GroundGeometry,
                                             calibrated: Bool) -> String {
        if tooClose { return "太近（盲區內）" }
        guard let d, d.isFinite else { return "距離未知" }
        return geo.displayRange(distanceM: d,
                                depthScaleCalibrated: calibrated)
    }

    nonisolated static func dirOf(lat: Double?, bearing: Double) -> String {
        if let lat {
            if lat < -0.45 { return "左前方" }
            if lat > 0.45 { return "右前方" }
            return "正前方"
        }
        if bearing < -12 { return "左前方" }
        if bearing > 12 { return "右前方" }
        return "正前方"
    }

    nonisolated static func arrowOf(lat: Double?, bearing: Double) -> String {
        switch dirOf(lat: lat, bearing: bearing) {
        case "左前方": return "↖"
        case "右前方": return "↗"
        default: return "↑"
        }
    }

    // MARK: - 發布單一狀態（主執行緒）

    private func publish(obstacles newObstacles: [Obstacle], frame: FrameStamp,
                         depthFresh: Bool, blind: Double,
                         maxTiltDeg: Double = 90,
                         fpsNow: Double = 99, qualityIssue: String? = nil,
                         calibrationReasons: [String] = [],
                         depthCaptureT: TimeInterval? = nil,
                         depthScanEvaluable: Bool = false,
                         depthScanned: Bool = false,
                         obstacleSaturated: Bool = false,
                         laneBlockedLeft: Bool = false,
                         laneBlockedRight: Bool = false,
                         sidePlaneBlockedLeft: Bool = false,
                         sidePlaneBlockedRight: Bool = false,
                         dropOffUnevaluable: Bool = false,
                         coverageBands:
                             [DepthEstimator.DepthCoverageBand] = [],
                         maxContinuousUnknownM: Double = 0,
                         maxContinuousUnknownLane: String? = nil,
                         rejectedWideLaneBlock: Bool = false,
                         depthSaturatedNear: Bool = false,
                         frameTilt: Double? = nil,
                         frameRoll: Double? = nil,
                         frameYaw: Double? = nil,
                         frameYawRate: Double = 0,
                         yawMeasured: Bool = false,
                         swapGeneration: Int? = nil,
                         sideWalls newSideWalls: SideWallDetector.Pair? = nil) {
        // 成對換版發布邊界重驗：呼叫端核對與 publish
        // 執行之間 beginModelSwap 可插入（背景執行緒，
        // 不需 MainActor），舊世代結果不得在 swapping
        // 窗口發布 clear/聲震。
        if let swapGeneration {
            let swapNow = currentModelSwapState()
            guard !swapNow.swapping,
                  swapNow.generation == swapGeneration else {
                notePublishGuardDrop("modelSwap")
                if isRunning {
                    applyNotReady("模型切換中，警告暫停")
                }
                return
            }
        }
        // P0 #7 發布時重驗新鮮度（舊版只查 isRunning）：推論期間相機
        // 中斷/傾出範圍/stop→restart，舊幀 clear 會蓋回 notReady 或
        // 污染新 session。任一不過直接丟棄，且不更新擷取錨點，
        // watchdog 才能如期降級（更新了等於替舊幀續命）。
        // 年齡錨點一律幀擷取時刻（單調）：state 寫入（didSet）與
        // watchdog 都從擷取起算，0.7 秒舊幀只剩 0.5 秒綠窗，
        // 不再以發布當下時間續命 1.2 秒（舊殘留約 2–2.15 秒）。
        let frameAge = frame.age()
        let captureUptime = ProcessInfo.processInfo.systemUptime - frameAge
        pendingStateAnchorUptime = captureUptime
        defer { pendingStateAnchorUptime = nil }
        guard isRunning, frame.generation == currentGeneration() else {
            notePublishGuardDrop(isRunning
                ? "generationMismatch" : "notRunning")
            return
        }
        // 綁 CameraSession (generation, launchEpoch)
        // （第5輪整合）：相機重啟換 epoch 後舊幀丟棄。
        guard frame.cameraGeneration == camera.currentGeneration,
              frame.launchEpoch == camera.currentLaunchEpoch
        else {
            notePublishGuardDrop("cameraEpochMismatch")
            return
        }
        guard frameAge <= FrameStamp.maxAge else {
            notePublishGuardDrop("frameTooOld")
            return
        }
        if cameraInterrupted {
            applyNotReady("相機中斷")
            return
        }
        lastPublishCaptureUptime = captureUptime
        // fps NaN/inf/負值 fail-closed 顯示 0 並在
        // 下方 degraded 明示，不把 NaN 寫進 Published
        // 讓 UI/bridge 比較全失效。
        fps = fpsNow.isFinite && fpsNow >= 0 ? fpsNow : 0
        // 傾角/roll/gyro 用發布當下值，不用推論開始的快照。
        let tilt = tiltDeg
        let roll = rollDeg
        guard motionAgeSeconds() < 1 else {
            notePublishGuardDrop("motionStale")
            applyNotReady("陀螺儀無資料，警告暫停")
            return
        }
        // 障礙物數值 NaN/inf fail-closed（發布邊界
        // 最後防線，含未知/coasting 層）：dist 非有限
        // 視為距離未知（擋綠）、lat 視為未知、bearing
        // 視為正前方、ttc 作廢、半寬/不確定性給保守
        // 值，等級至少 caution；下方 degraded 明示
        // 並擋方向。不可讓 NaN 進排序/min/走廊判定
        // （比較恆 false）把近物洗成 clear/排到最後。
        var sanitizedObstacles = newObstacles
        var obstacleNumericInvalid = false
        for i in sanitizedObstacles.indices {
            var o = sanitizedObstacles[i]
            var invalid = false
            if let d = o.dist, !d.isFinite || d <= 0 {
                o.dist = nil; invalid = true
            }
            if let l = o.lat, !l.isFinite {
                o.lat = nil; invalid = true
            }
            if !o.bearing.isFinite {
                o.bearing = 0; invalid = true
            }
            if let t = o.ttc, !t.isFinite || t < 0 {
                o.ttc = nil; o.ttcIsMeasured = false
                invalid = true
            }
            if !o.halfWidth.isFinite || o.halfWidth < 0 {
                o.halfWidth = 0.6; invalid = true
            }
            if !o.latUncertainty.isFinite
                || o.latUncertainty < 0 {
                o.latUncertainty = 0.5; invalid = true
            }
            if invalid {
                obstacleNumericInvalid = true
                if o.level < .caution { o.level = .caution }
            }
            sanitizedObstacles[i] = o
        }
        // 下方全程用消毒後清單（同名遮蔽，防漏改一處
        // 又讀到 NaN 原清單）。
        let newObstacles = sanitizedObstacles
        obstacles = newObstacles
        // PDR 記錄本幀實測（只讀，不回寫決策）並刷新
        // 幽靈清單（display-only）。
        motionLock.lock()
        for o in newObstacles where !o.coastUncertain && !o.provisional {
            if let d = o.dist, let l = o.lat {
                pdr.observe(
                    id: o.id, label: o.label,
                    superClassRaw: o.superClass.rawValue,
                    lat: l, dist: d, widthM: o.widthM,
                    confidence: o.level >= .danger ? 0.9 : 0.7,
                    t: captureUptime)
            }
        }
        retainedGhosts = pdr.ghosts(
            t: captureUptime,
            visibleIDs: Set(newObstacles.map { $0.id }))
        motionLock.unlock()
        // 側牆顯示與本幀同源；nil（非 processFrame 路徑）
        // 清空，不殘留舊牆線。
        sideWalls = newSideWalls ?? SideWallDetector.Pair()
        lastDepthCaptureT = depthCaptureT
        // 傾角閘門改 Geometry tiltGate（第5輪整合，含 bias
        // 與遲滯帶）：accepted 才可評估/給 clear/方向；
        // hysteresisHold 降級明示、不可 clear（幾何回 nil）；
        // paused 暫停。roll 上限用單一真相常數。
        let publishGeo = geometrySnapshot()
        // 有效盲區（傾角閘門前先算，暫停路徑亦同步）：
        // 取幀值 blind、發布當下 tilt/roll 重算值、
        // 與 raw blindZoneM（motion handler 最近寫入
        // 者）三者最大——任一來源顯示盲區較大都不可
        // 被其他來源洗小給綠。NaN/inf/負值一律以 99
        // 哨兵計 fail-closed（max(NaN, x)=NaN 會讓
        // > danger 門檻恆 false 靜默給綠）。算完寫回
        // blindZoneM，UI/bridge 顯示與降級判定同源；
        // motion handler 持續以當下幾何覆寫 raw 值，
        // 寫回不會永久 latch 大盲區。
        func sanitizedBlind(_ v: Double) -> Double {
            v.isFinite && v >= 0 ? v : 99
        }
        let currentBlind = publishGeo.blindZoneM(
            tiltDeg: tilt, rollDeg: roll, uCenter: 0.5) ?? 99
        let effectiveBlind = max(sanitizedBlind(blind),
                                 sanitizedBlind(currentBlind),
                                 sanitizedBlind(blindZoneM))
        blindZoneM = effectiveBlind
        let gate = publishGeo.tiltGate(rawTiltDeg: tilt,
                                       wasInRange: tiltInRange)
        tiltInRange = gate != .paused
        guard gate == .accepted,
              abs(roll) <= GroundGeometry.maxRollDegForWarning else {
            let effTilt = publishGeo.effectiveTiltDeg(
                rawTiltDeg: tilt) ?? tilt
            let reason = abs(roll)
                    > GroundGeometry.maxRollDegForWarning
                ? "手機側傾，請扶正，警告暫停"
                : gate == .hysteresisHold
                ? "角度在邊界，重新確認中，警告暫停"
                : effTilt < 0
                ? "手機後仰，後鏡頭沒有朝向路面，警告暫停"
                : effTilt < 50 ? "角度太低，請把手機立起來，警告暫停"
                : "角度太直，警告暫停"
            setDegradedItems(DegradedReasonClassifier.items(
                texts: [reason],
                directionBlockedTexts: [reason]))
            coverageAssessment = CoverageAssessment(
                degraded: degradedReasonItems,
                directionBlocked: degradedReasonItems)
            sideWalls = SideWallDetector.Pair()
            warnTargetId = nil; nearestId = nil
            nearestSrcBoxBottomClipped = false
            state = WarningState(level: .degraded,
                                 bannerText: "⚠ \(reason)，無法確認前方是否安全",
                                 nearestArrow: "?",
                                 nearestTitle: "無法確認前方",
                                 nearestDistance: "",
                                 nearestSub: reason,
                                 gateReady: false, modeLabel: "警告暫停")
            // 方向鎖空窗防護（第2輪A P1-8）：暫停/掉幀不立即
            // 清鎖，鎖保留至自然到期。
            expireDirectionLockIfStale()
            updatePiPWarningBanner()   // 傾角降級同步浮窗橫幅
            noteAccessibilityDegradedState()
            // P0 #9：轉入暫停發一次非視覺訊號（內把關不重發）。
            signalPausedIfNeeded()
            return
        }

        // 警告目標挑選：只挑走廊內（區間重疊）caution 以上者觸發
        // 閃避方向/聲震；走廊外障礙不觸發閃避（往旁邊閃可能正好
        // 撞上它），另以 sideTarget 呈現 caution 橫幅但無方向指令。
        // 走廊內排序：等級高者先，同等級 TTC 小者先（接近中的
        // 3m 比靜止的 2m 更急），再比距離。舊版只比等級＋距離，
        // 快速接近的車輛排在靜止近物後面，方向對著錯的目標。
        // provisional caution 以上一律進 warnTarget 給聲震：
        // 舊版限 1.8+步速（約3.2m），4m 快速接近 cold 已
        // caution 卻無聲震，確認關聯一斷軌就沉默到近距。
        // 遠距 provisional 方向保守 stop（下方把關），
        // 不憑單幀/單圖給閃避方向，但不可沉默。
        // sorted closure 內的 nested func 不繼承 MainActor 隔離，
        // 步速先在隔離內快照，排序全程用同一值（語意不變）。
        let currentWalkSpeed = effectiveWalkSpeed
        let warnTarget = newObstacles
            .filter { $0.level >= .caution && $0.inCorridor }
            .sorted {
                if $0.level != $1.level { return $0.level > $1.level }
                // 實測 TTC 與先驗不混比（P0-6）：換算成等效距離
                // （實測 ttc×步速、先驗即距離），小者先。
                func urgency(_ o: Obstacle) -> Double {
                    if o.ttcIsMeasured, let t = o.ttc {
                        return min(o.dist ?? 99, t * max(currentWalkSpeed, 0.6))
                    }
                    return o.dist ?? 99
                }
                let u0 = urgency($0), u1 = urgency($1)
                if abs(u0 - u1) > 0.05 { return u0 < u1 }
                return ($0.dist ?? 99) < ($1.dist ?? 99)
            }.first
        let sideTarget = warnTarget == nil ? newObstacles
            .filter { $0.level >= .caution && !$0.inCorridor }
            .min { ($0.dist ?? 99) < ($1.dist ?? 99) } : nil
        // 顯示的最近物優先走廊內（與警告相關者），無才看走廊外。
        let nearest = newObstacles.filter { $0.inCorridor }
            .min { ($0.dist ?? 99) < ($1.dist ?? 99) }
            ?? newObstacles.min { ($0.dist ?? 99) < ($1.dist ?? 99) }

        warnTargetId = warnTarget?.id
        nearestId = nearest?.id
        // VO 框底短句旗標：顯示中目標（warn/side/
        // nearest 優先序同 sub 組裝）src 含框底裁切。
        nearestSrcBoxBottomClipped =
            (warnTarget ?? sideTarget ?? nearest)?
                .srcText.contains("框底裁切") ?? false
        var degraded: [String] = []
        // 擋方向的降級（第5輪P1 degraded仍給方向）：幾何/
        // 掃描/姿態不可信時方向一律 stop；未校準亦擋方向
        // （見下方 calibrationReasons），靜音/單通道關閉
        // 只降級不擋。
        var directionBlocked: [String] = []
        // depthFresh 發布當下重驗（P0-4）：推論期間圖齡
        // 可能已越圖齡上限，processFrame 的旗標會過期。
        let depthAgeNow = depthCaptureT.map {
            Date().timeIntervalSince1970 - $0
        }
        let depthFreshNow = depthFresh
            && (depthAgeNow.map {
                $0 >= -0.1
                    && $0 <= DepthEstimator.maxDepthAgeSeconds
            } ?? false)
        // ready 遮罩強化：@Published depthReady 快取可能
        // 落後實體（換版窗口/unload 後），以實體
        // loadedBackend 為準；未載入誠實標選擇後端，
        // 無圖/掃描不可評估時帶實際後端名。
        let effectiveDepthReady = depthReady
            && depth.loadedBackend != nil
        let actualBackendName = depth.loadedBackend?
            .displayName ?? "未載入"
        if depthOn, !effectiveDepthReady {
            degraded.append(
                "深度模型未載入（選擇 \(depthBackend.displayName)），未知障礙層停用")
            directionBlocked.append("深度模型未載入")
        } else if depthOn, !depthFreshNow {
            degraded.append(
                "深度資料更新中（實際後端 \(actualBackendName)），未知障礙層未確認")
            directionBlocked.append("深度資料未更新")
        } else if depthOn, !depthScanEvaluable || !depthScanned {
            // 有新鮮圖但未掃描/unevaluable（P0-3/4）：
            // 未知層等於沒看過，不可綠、不可給方向。
            degraded.append(
                "未知障礙掃描無法評估（實際後端 \(actualBackendName)），柱子可能漏檢")
            directionBlocked.append("未知障礙掃描無法評估")
        } else if !depthOn {
            degraded.append("深度輔助已關閉")
            directionBlocked.append("深度輔助已關閉")
        }
        // PiP 背景 GPU 深度暫停（v1.54）：背景不排 GPU
        // 深度（scheduleDepthIfDue 閘門），即使舊圖尚在
        // 1.2 秒新鮮窗內亦明示降級＋擋方向，不等過期才
        // 誠實；回前景自動恢復排深度、新圖到達後本項
        // 自然消失。ANE 後端背景照常，不進此項。
        if depthOn,
           UIApplication.shared.applicationState == .background,
           depthBackendUsesGPU() {
            degraded.append(
                "PiP 背景：GPU 深度後端已暫停（實際後端 \(actualBackendName)），未知障礙層未確認")
            directionBlocked.append("背景 GPU 深度暫停")
        }
        if obstacleSaturated {
            degraded.append("障礙物過多或近距目標未確認，部分可能未列入")
            directionBlocked.append("障礙物過多或近距目標未確認")
        }
        // 分車道/落差降級（整合接線）：只在深度圖新鮮且
        // 掃描可評估時呈現（過期/unevaluable 已由上方
        // 分支全擋，舊旗標不重複呈現）。側車道不足只
        // 降級＋擋該側（effective 旗標傳 avoidDirection
        // 排除該側車道），另一側可評估仍可給方向；
        // 落差不可評估可能任一側漏檢，降級＋全擋方向。
        let laneScanUsable = depthOn && depthFreshNow
            && depthScanEvaluable && depthScanned
        var effectiveLaneBlockedLeft = laneScanUsable
            && laneBlockedLeft
        var effectiveLaneBlockedRight = laneScanUsable
            && laneBlockedRight
        // TierA/TierB 側平面（右牆維修 A）：只擋該側閃避，
        // 不進 degraded 清單（不擋綠、不降級）——側牆
        // 不因旗標本身降級。下方 avoidDirection
        // 處 OR 進 laneBlockedLeft/Right。
        let effectiveSidePlaneBlockedLeft = laneScanUsable
            && sidePlaneBlockedLeft
        let effectiveSidePlaneBlockedRight = laneScanUsable
            && sidePlaneBlockedRight
        if effectiveLaneBlockedLeft {
            degraded.append("左側深度覆蓋不足，左側可能有未列入障礙物，不往左閃避")
        }
        if effectiveLaneBlockedRight {
            degraded.append("右側深度覆蓋不足，右側可能有未列入障礙物，不往右閃避")
        }
        if laneScanUsable, dropOffUnevaluable {
            degraded.append("落差偵測無法評估，路面落差可能漏檢")
            directionBlocked.append("落差偵測無法評估")
        }
        // Q5 CoverageAssessment 單一真相（publish
        // 每幀）：幾何 1.2m 起每 0.6m 平面驗 ±0.6m
        // 至 6m（與 PiP 一致且不低於現行標準），
        // 任一平面不可算/覆蓋不足擋綠擋藍；文案講
        // 最遠可評估距離＋處置。方向不 blanket 擋：
        // warnTarget 分支依目標/驗證平面分級。
        // 車路永不進本評估、不讀 rangeM=10。
        var assessment = CoverageAssessment(
            geometry: publishGeo.coverageAssessment(
                tiltDeg: tilt, rollDeg: roll),
            depthBands: laneScanUsable ? coverageBands : [],
            maxContinuousUnknownM: maxContinuousUnknownM,
            maxContinuousUnknownLane: maxContinuousUnknownLane,
            depthBackendName: actualBackendName,
            tiltDeg: tilt,
            assessedAtUptime:
                ProcessInfo.processInfo.systemUptime)
        if !assessment.geometryCovered6m {
            let maxText = String(
                format: "%.1f", assessment.maxEvaluableGroundM)
            degraded.append(
                "前方覆蓋不足：最遠可評估距離約\(maxText)公尺，"
                + "未覆蓋至6公尺，不給綠燈/實心藍帶"
                + (noGreenMode
                    ? "（目前高度為 no-green 模式，警告照常）"
                    : "")
                + "，請提高手機、調整角度或修正高度設定")
        }
        // Q5 深度分帶結構性破洞：中央縱帶/遠帶整段
        // 無效擋綠（結構性洞、非門檻值調整，60% 閘
        // 維持）；側帶破洞擋該側方向＋降級。結果
        // 結構化回傳哪帶哪側，文案講明。shadow 記帳：
        // backend×tilt×分帶分佈變化時進 log，供日後
        // 門檻決策，不盲改門檻。
        if laneScanUsable, !coverageBands.isEmpty {
            let holes = assessment.structuralHoles
            if !holes.isEmpty {
                let holeText = holes.map { band in
                    let laneName = band.lane == "left" ? "左"
                        : band.lane == "right" ? "右" : "中央"
                    return "\(laneName)車道"
                        + "\(String(format: "%.1f", band.nearM))"
                        + "–\(String(format: "%.1f", band.farM))公尺帶"
                }.joined(separator: "、")
                degraded.append(
                    "深度分帶覆蓋不足（\(holeText)），"
                    + "該區可能有未列入障礙物，不給綠燈")
                if holes.contains(where: { $0.lane == "left" }) {
                    effectiveLaneBlockedLeft = true
                }
                if holes.contains(where: { $0.lane == "right" }) {
                    effectiveLaneBlockedRight = true
                }
            }
            let shadowKey = actualBackendName
                + "|\(Int(tilt.rounded()))|"
                + coverageBands.map {
                    "\($0.lane):\(Int($0.nearM * 10)):"
                    + "\($0.coverage.map { Int($0 * 100) } ?? -1)"
                }.joined(separator: ",")
                + "|unk\(String(format: "%.1f", maxContinuousUnknownM))"
                + (maxContinuousUnknownLane ?? "-")
            if shadowKey != lastCoverageShadowKey {
                lastCoverageShadowKey = shadowKey
                Self.log.info(
                    "depth coverage shadow \(shadowKey, privacy: .public)")
            }
        }
        // Q6 飽和揭露：被拒寬塊/近距飽和明示。
        if laneScanUsable, rejectedWideLaneBlock {
            degraded.append(
                "前方寬塊阻擋被拒絕判讀，該側不可判淨空，部分可能未列入")
            directionBlocked.append("障礙物過多或近距目標未確認")
        }
        if laneScanUsable, depthSaturatedNear {
            degraded.append(
                "近距深度飽和，近距離障礙可能未列入")
            directionBlocked.append("障礙物過多或近距目標未確認")
        }
        if !yawMeasured {
            degraded.append("轉向未量測，橫向位置可能偏差")
            directionBlocked.append("轉向未量測")
        } else if !frameYawRate.isFinite
                    || abs(frameYawRate) > 35 {
            degraded.append("轉向中，橫向位置重新確認")
            directionBlocked.append("轉向中")
        }
        // 幀姿態與發布當下姿態差 >6°（tilt/roll/yaw
        // 任一，yaw 差環繞 ±180 展開）：障礙 lat/車道
        // 以幀姿態算已不代表現在，同步進 degraded
        // （擋綠）並擋方向，不可只擋方向卻仍給 clear。
        // 幀姿態缺失/非有限、當下 yaw 缺失/非有限，
        // 無法證明同步，同樣 fail-closed 降級。
        var poseChanged = false
        if let frameTilt, frameTilt.isFinite, tilt.isFinite {
            if abs(frameTilt - tilt) > 6 { poseChanged = true }
        } else { poseChanged = true }
        if let frameRoll, frameRoll.isFinite, roll.isFinite {
            if abs(frameRoll - roll) > 6 { poseChanged = true }
        } else { poseChanged = true }
        if let frameYaw, frameYaw.isFinite,
           let currentYaw = yawDeg, currentYaw.isFinite {
            var dYaw = currentYaw - frameYaw
            while dYaw > 180 { dYaw -= 360 }
            while dYaw < -180 { dYaw += 360 }
            if abs(dYaw) > 6 { poseChanged = true }
        } else { poseChanged = true }
        if poseChanged {
            degraded.append("姿態變化中，橫向位置重新確認")
            directionBlocked.append("姿態變化中")
        }
        if obstacleNumericInvalid {
            degraded.append("障礙物距離數值異常，無法確認前方是否安全")
            directionBlocked.append("障礙物距離數值異常")
        }
        // P0 #6：降級門檻是 danger 半徑不是 1.4m。盲區 >1.2m 時
        // danger 範圍整段看不見，舊門檻讓 tilt 約 77.5–81.8° 仍可
        // 給綠；上限角度由盲區反推（maxTiltDeg），提示使用者傾斜。
        // blind=99 是算不出（tilt 超出幾何範圍）的哨兵，不可當公尺顯示。
        // effectiveBlind 已在傾角閘門前算好（含 raw
        // blindZoneM、NaN 以 99 計）並寫回 blindZoneM。
        // maxTiltDeg NaN 時 Int() 轉換會 trap，消毒後
        // 才進文案。
        let safeMaxTiltDeg = maxTiltDeg.isFinite
            ? min(max(maxTiltDeg, 0), 90) : 90
        if effectiveBlind > GroundGeometry.dangerDistM {
            directionBlocked.append("近距離盲區過大")
            degraded.append(effectiveBlind < 90
                ? "角度太直，近距離盲區約\(String(format: "%.1f", effectiveBlind))公尺，請傾斜手機（上限約\(Int(safeMaxTiltDeg.rounded()))°）"
                : "角度太直，近距離盲區無法估算，請傾斜手機（上限約\(Int(safeMaxTiltDeg.rounded()))°）")
        }
        // 近距離橫向盲區（P0-8）：danger 距離處可見橫向範圍
        // （含 tilt/roll，第2輪A P0-2）任一側 < 走廊半寬時，
        // 走廊兩側近處看不見，不可給綠。算不出範圍亦降級。
        let dangerLatRange = geometrySnapshot().visibleLatRangeM(
            atForwardM: GroundGeometry.dangerDistM,
            tiltDeg: frameTilt ?? tilt,
            rollDeg: frameRoll ?? roll)
        // 逐側帶號檢查（第4輪A P0-3）：舊版 min(abs) 在
        // roll 使可見範圍整段偏一側（left>0）時仍可能通過，
        // 另一側走廊盲區被漏判。
        if dangerLatRange == nil
            || dangerLatRange!.left > -GroundGeometry.coverageHalfWidthM
            || dangerLatRange!.right < GroundGeometry.coverageHalfWidthM {
            degraded.append("近距離左右視野不足，身體兩側可能有盲區")
            directionBlocked.append("近距離左右視野不足")
        }
        // FOV（P0 修復）：硬體值已知時焦距直接以硬體值計算，
        // 設定值差多少都不進計算、不再降級擋方向；只有校準
        // 紀錄 FOV 與硬體差 >5° 時，bias（舊 FOV 下擬合）＋
        // 硬體 FOV 組合未驗證，降級擋方向需重校。硬體值
        // 未知時才退回設定值 fallback（未驗證），降級擋方向
        // 不可當相符給綠。
        let fovUnknown = fovStatusUnknown
            || hardwareFovDeg == nil
            || !(hardwareFovDeg?.isFinite ?? false)
        let fovMismatch = !fovUnknown
            && (geometryCalibrationRecord.map { cal in
                hardwareFovDeg.map {
                    abs($0 - cal.longEdgeFovDeg)
                        > GroundGeometry.fovMismatchToleranceDeg
                } ?? false
            } ?? false)
        if fovUnknown {
            degraded.append(fovUnknownReason.map {
                "鏡頭視野角未確認（\($0)），以設定值估算未驗證，距離可能偏差，不給閃避方向"
            } ?? "鏡頭視野角未確認，以設定值估算未驗證，距離可能偏差，不給閃避方向")
            directionBlocked.append("鏡頭視野角未確認")
        } else if fovMismatch, let hw = hardwareFovDeg {
            degraded.append("校準視野角與鏡頭規格不符（鏡頭約\(Int(hw.rounded()))°），需重新校準，不給閃避方向")
            directionBlocked.append("校準視野角與鏡頭不符")
        }
        if !cameraReadyState || !camera.isReady {
            degraded.append("相機串流未驗證就緒")
            directionBlocked.append("相機串流未驗證就緒")
        }
        if muted { degraded.append("靜音中") }
        if !soundOn { degraded.append("警告聲音已關閉") }
        else if Date() >= mutedUntil,
                let reason = sound.degradationReason {
            // 音量 0/過低、session 未啟動、來電中斷：聲音通道
            // 實際不可用，不可給綠、不可假裝聽得到。
            degraded.append(reason)
        }
        // P0：震動是主要警告通道，關閉/不可用不可給綠。
        if !vibrationOn { degraded.append("震動已關閉") }
        else if !haptics.isReady { degraded.append("震動不可用") }
        // 雙通道關閉不可繞過（第5輪P1）：聲音與震動都
        // 不可用（關閉或靜音＋震動關）時方向指令無非視覺
        // 送達管道，只給 stop＋明示，不假裝已警告。
        let soundUsable = soundOn && Date() >= mutedUntil
            && sound.degradationReason == nil
        let hapticUsable = vibrationOn && haptics.isReady
        if !soundUsable, !hapticUsable {
            degraded.append("警告聲音與震動皆不可用")
            directionBlocked.append("警告聲音與震動皆不可用")
        }
        // P0：辨識太慢時畫面狀態已過期（步行 1.4m/s），不可給綠。
        if !fpsNow.isFinite || fpsNow < 3 {
            degraded.append("辨識速度過慢")
            directionBlocked.append("辨識速度過慢")
        }
        // P0：太暗/過曝時偵測器等於看不見，不可給綠。
        if let qualityIssue {
            degraded.append(qualityIssue)
            directionBlocked.append(qualityIssue)
        }
        // 過熱明示降級（不降速，Howard 2026-12-21 確認）：
        // 系統可能硬體節流，實際 fps 以實測為準，不給綠。
        switch ProcessInfo.processInfo.thermalState {
        case .critical, .serious:
            degraded.append("裝置過熱")
        default: break
        }
        // 未校準（幾何/深度任一）擋左右閃避方向（fail-closed）：
        // 距離誤差上界達 46% 時，真距 1.8m 可報成 2.6m，車道
        // 是在錯誤平面驗的；以最壞情況驗車道仍須信任該上界
        // 與橫向誤差模型，故不採。只給 stop/警告＋誠實文案，
        // caution/danger 照常觸發。排在清單尾端，讓可立即
        // 處理的原因（靜音/過熱/盲區）先顯示。
        if !calibrationReasons.isEmpty {
            directionBlocked.append(
                "距離未校準（幾何或深度尺度），車道平面不可信")
        }
        degraded.append(contentsOf: calibrationReasons)
        // 走廊內 ≤6m 有障礙物（即使未達警告門檻）不給綠（clearBlocker）
        // P0：距離未知或 6m 內任何障礙（含通道外）都擋綠；
        // 舊版只看通道內，側邊近障礙/未知距離仍可綠色。
        let corridorPresent = newObstacles.contains {
            $0.dist == nil || ($0.dist ?? 99) <= 6
        }

        // Q5 composeSub 共用：四分支＋danger 停留
        // 全走此組裝，degraded 非空必附降級、
        // directionBlocked 非空必附擋方向，不因
        // 分支（side caution 等）遺漏。等級不因
        // 降級掩蓋警告，聲震不變。
        func composeSub(_ parts: [String]) -> String {
            // Howard 定案不顯示五項：parts 切段濾
            // （srcText 幾何/框底段移除、其他段保留），
            // directionBlocked 全濾（落差/過多/飽和
            // 變體不露名，只留泛稱不給閃避方向）；
            // 安全判定讀未濾 directionBlocked/degraded
            // 本體，不因顯示濾除放行。
            var out = parts
                .map(HiddenDegradedDisplay.visibleText)
                .flatMap {
                    $0.split(whereSeparator: { "·；;".contains($0) })
                        .map {
                            $0.trimmingCharacters(
                                in: .whitespacesAndNewlines)
                        }
                }
                .filter { !$0.isEmpty }
            if !directionBlocked.isEmpty {
                let visibleBlocked = HiddenDegradedDisplay
                    .visibleTexts(directionBlocked)
                let text = (visibleBlocked.isEmpty
                    ? "不給閃避方向"
                    : visibleBlocked.joined(separator: "、")
                        + "，不給閃避方向")
                if !out.contains(where: {
                    $0.contains("不給閃避方向")
                }) { out.append(text) }
            }
            // 降級理由全文不進 sub，只給可見項數；
            // 詳情在設定 sheet。定案不顯示項不計數
            // （單一 predicate，含飽和變體）。
            let visibleCount = degraded.filter {
                !HiddenDegradedDisplay.visibleText($0).isEmpty
            }.count
            if visibleCount > 0,
               !out.contains(where: {
                   $0.contains("未全覆蓋")
               }) {
                out.append("未全覆蓋（降級\(visibleCount)項）")
            }
            return out.joined(separator: " · ")
        }
        var level: WarningLevel
        var banner: String
        var arrow = "↑", title = "", distance = "", sub = ""
        var direction: String?

        if let target = warnTarget {
            level = target.level
            // 方向只經 resolveAvoidDirection 一處裁決，橫幅/文案與下方
            // 聲音/震動讀同一結果；不可在此把新方向覆寫回舊鎖定方向
            // 冒充 fresh——續鎖只准 fresh 實算同向時（P1-8）。
            // urgent 定義（第2輪A P1-9）：舊版只認 dist≤1.2，
            // TTC 觸發的 danger（遠處快速接近）、裁切/貼臉
            // （dist=盲區上限或未知）換向都要等滿鎖＋3 幀。
            // danger 且（近距/貼臉/實測 TTC≤2 秒/距離未知）
            // 皆屬急迫，2 幀確認且不等鎖到期。
            // urgent 漏類別補齊（第5輪P1）：caution 但
            // TTC 極短/貼臉/距離未知/provisional 近距同樣
            // 不可等滿鎖。
            let urgent = (level == .danger
                && ((target.dist ?? 99) <= 1.8
                    || target.tooClose
                    || target.dist == nil
                    || (target.ttcIsMeasured
                        && (target.ttc ?? 99) <= 2.0)))
                || target.tooClose
                || (target.dist ?? 99) <= 1.0
                || (target.ttcIsMeasured
                    && (target.ttc ?? 99) <= 1.5)
                || (target.provisional
                    && (target.dist ?? 99) <= 1.8)
            // blocksAhead 前方阻擋（第5輪整合）：任一走廊內
            // caution+ 寬塊阻擋者存在，方向強制 stop
            // （前方阻擋請停下，不給閃避方向）。
            let blocksAhead = newObstacles.contains {
                $0.blocksAhead && $0.inCorridor
                    && $0.level >= .caution
            }
            if blocksAhead {
                directionBlocked.append("前方阻擋，請停下")
                if !degraded.contains("前方阻擋，請停下") {
                    degraded.append("前方阻擋，請停下")
                }
            }
            // 無實測 coasting 目標不可單獨產生閃避方向：
            // 位置未經本幀確認，方向可能是假的；只警告＋
            // stop（fail-closed），等重新實測再給方向。
            if target.coastUncertain {
                directionBlocked.append(
                    "目標短暫漏偵測且無實測接近速率")
            }
            // 遠距 provisional（未確認）只給聲震＋stop：
            // 近距（≤1.8+步速）維持原方向流程，遠距不憑
            // 單幀/單圖承諾閃避側，確認後再給方向。
            if target.provisional, !target.tooClose,
               (target.dist ?? 99) > 1.8 + effectiveWalkSpeed {
                directionBlocked.append(
                    "新障礙確認中，保守停下")
            }
            // Q5 方向分級：覆蓋不足不 blanket 擋——
            // 目標與閃避驗證平面（target+1m）在
            // maxEvaluableGroundM 與中央深度分帶
            // 覆蓋內、且該側覆蓋通過時可給方向；
            // 超出才擋。側別幾何覆蓋不足逐側擋。
            if assessment.coverageBlocksDirection(
                targetDistM: target.dist) {
                directionBlocked.append(
                    "前方覆蓋不足，目標超出可評估距離")
            }
            let verifyPlaneM = (target.dist ?? 6) + 1.0
            let geoLeftBlocked =
                assessment.geometry.leftCoveredThroughM
                    < verifyPlaneM
            let geoRightBlocked =
                assessment.geometry.rightCoveredThroughM
                    < verifyPlaneM
            direction = !directionBlocked.isEmpty ? "stop"
                : resolveAvoidDirection(
                    fresh: avoidDirection(
                        target: target, all: newObstacles,
                        frameTilt: frameTilt ?? tilt,
                        frameRoll: frameRoll ?? roll,
                        laneBlockedLeft: effectiveLaneBlockedLeft
                            || effectiveSidePlaneBlockedLeft
                            || geoLeftBlocked,
                        laneBlockedRight: effectiveLaneBlockedRight
                            || effectiveSidePlaneBlockedRight
                            || geoRightBlocked),
                    urgent: urgent)
            if !directionBlocked.isEmpty {
                // P0：一幀 blocked 不可清鎖——次幀立即反向會
                // 與使用者正執行的原側閃避相衝。轉 stop 過渡
                // 保留原側，反向須 stop 停留＋連續確認。
                transitionDirectionLockToStop()
            }
            let avoid = avoidText(direction: direction)
            banner = level == .danger ? "⚠ 危險 — \(avoid)" : "⚠ 注意 — \(avoid)"
            arrow = Self.arrowOf(lat: target.lat, bearing: target.bearing)
            title = "\(target.label) \(Self.dirOf(lat: target.lat, bearing: target.bearing))"
            distance = target.distRangeText
            // P0 #10：警告中 degraded 清單不顯示，震動失效須在此明示，
            // 否則使用者以為震動通道還在、只剩聲音/畫面卻不自知。
            var subParts = [target.ttcText, target.srcText, avoid]
            if vibrationOn, !haptics.isReady {
                subParts.append("震動不可用，請靠聲音與畫面")
            }
            if soundOn, Date() >= mutedUntil,
               let reason = sound.degradationReason {
                // 音量0 不進顯示（composeSub 亦切段濾，
                // 雙重把關）；音量過低照顯示。
                let visibleReason = HiddenDegradedDisplay
                    .visibleText(reason)
                if !visibleReason.isEmpty {
                    subParts.append(visibleReason)
                }
            }
            // 警告中 degraded 理由不截斷（第5輪P1）。
            sub = composeSub(subParts)
        } else if let side = sideTarget {
            // 走廊外 caution：橫幅提醒但不給閃避方向、不發方向
            // 聲震（direction 維持 nil，下方走 resetGate 分支）；
            // 往旁邊閃可能正好撞上它，正確動作是自己看路。
            level = .caution
            banner = "⚠ 注意 — 側邊有障礙物，仍請自己看路"
            arrow = Self.arrowOf(lat: side.lat, bearing: side.bearing)
            title = "\(side.label) \(Self.dirOf(lat: side.lat, bearing: side.bearing))"
            distance = side.distRangeText
            sub = composeSub(
                [side.ttcText, side.srcText,
                 "不在正前方走廊，不給閃避方向"])
        } else if let near = nearest {
            level = (degraded.isEmpty && !corridorPresent) ? .clear : .degraded
            // degraded 非空不組 clear 肯定文案。
            banner = corridorPresent
                ? (degraded.isEmpty
                    ? "⚠ 偵測中，前方有障礙物，仍請自己看路"
                    : "⚠ 偵測中，前方未全覆蓋且有障礙物，仍請自己看路")
                : degraded.isEmpty
                ? "✓ 偵測中，沒有立即警告，仍請自己看路"
                : "⚠ 偵測中，但前方未全覆蓋，仍請自己看路"
            arrow = Self.arrowOf(lat: near.lat, bearing: near.bearing)
            title = "\(near.label) \(Self.dirOf(lat: near.lat, bearing: near.bearing))"
            distance = near.distRangeText
            sub = composeSub([near.ttcText, near.srcText])
            if sub.isEmpty { sub = "仍請自己看路" }
        } else {
            level = degraded.isEmpty ? .clear : .degraded
            banner = degraded.isEmpty
                ? "✓ 偵測中，沒有立即警告，仍請自己看路"
                : "⚠ 偵測中，但前方未全覆蓋，仍請自己看路"
            title = degraded.isEmpty
                && depthFreshNow && depthScanned
                && depthScanEvaluable
                ? "沒有偵測到障礙物" : "未確認前方淨空"
            sub = degraded.isEmpty
                ? "細桿遠距可能漏，仍請自己看路"
                : composeSub(["仍請自己看路"])
        }

        // danger 停留階梯降級，不直跳綠：以最後 danger 幀起算
        // （舊版以進入 danger 起算，danger 持續越久解除時越能
        // 直跳綠色）。0.9 秒內維持 danger（目標消失可能是漏
        // 偵測，不可立刻宣稱安全）；之後 1.5 秒內 clear 先降為
        // degraded 黃色過渡，確認前方再走，期滿才可給綠。
        // caution 目標在停留期內照常給方向，但等級維持 danger。
        let publishNow = Date()
        if level == .danger {
            lastDangerAt = publishNow
        } else if publishNow.timeIntervalSince(lastDangerAt) < 0.9 {
            level = .danger
            if warnTarget == nil {
                banner = "⚠ 危險 — 請停下，確認左右再走"
                direction = "stop"
                if nearest == nil {
                    arrow = "↑"; title = "請停下確認"
                    distance = ""; sub = "剛才前方有危險，確認左右再走"
                }
            }
        } else if level == .clear,
                  publishNow.timeIntervalSince(lastDangerAt) < 2.4 {
            level = .degraded
            banner = "⚠ 危險剛解除，仍請自己看路，確認前方再走"
            sub = [sub, "危險剛解除"].filter { !$0.isEmpty }
                .joined(separator: " · ")
        }
        // danger 停留分支亦附降級＋擋方向（composeSub）。
        if level >= .caution, !degraded.isEmpty
            || !directionBlocked.isEmpty {
            sub = composeSub([sub])
        }
        // Q5 結構化同步：同 id 去重合併、severity
        // 排序；字串欄由 items 衍生，兩欄同源。
        let degradedItems = DegradedReasonClassifier.items(
            texts: degraded,
            directionBlockedTexts: directionBlocked)
        degraded = degradedItems.map(\.text)
        directionBlocked = degradedItems
            .filter(\.blocksDirection).map(\.text)
        assessment.degraded = degradedItems
        assessment.directionBlocked = degradedItems
            .filter(\.blocksDirection)
        assessment.coverageReady = assessment.geometryCovered6m
            && assessment.structuralHoles.isEmpty
            && !assessment.depthBands.isEmpty
            && laneScanUsable && depthFreshNow
            && degraded.isEmpty
        coverageAssessment = assessment
        setDegradedItems(degradedItems)
        state = WarningState(level: level, bannerText: banner,
                             nearestArrow: arrow, nearestTitle: title,
                             nearestDistance: distance, nearestSub: sub,
                             gateReady: true, modeLabel: "偵測中")
        // PiP 橫幅隨 publish 同步（等級＋文案＋降級理由；
        // 背景續跑時浮窗即時反映，過期由 helper 誠實標示）。
        updatePiPWarningBanner()
        noteAccessibilityDegradedState()
        // P0 #9：曾發暫停訊號且 gateReady 已連續穩定、且無任何
        // degraded（深度過期/盲區/fps<3/未校準等）才發恢復訊號
        // （上升雙聲+短震）；degraded 時沉默＋畫面降級，不宣稱
        // 保護恢復。正有警告（含 danger 停留）時不疊加。
        signalResumedIfStable(
            warnTargetPresent: warnTarget != nil || level >= .caution,
            degradedPresent: !degraded.isEmpty)

        // 聲音/震動（靜音期間不發聲音、震動照發）。方向已在上方
        // 裁決完畢，此處只讀結果、不再動鎖：同方向續鎖正是舊版
        // 鎖永不過期的來源。節奏（退避/升級立即/換向立即）由
        // WarningSound/Haptics 共用的 AlertRepeatGate 把關，
        // 每幀呼叫 warn 即可，不在此另做冷卻計時。
        if let direction, level >= .caution {
            // P0 #10：warn 回 false = 確定沒響，當場標示降級，
            // 不等下一幀；失效回報 handler 亦會補上，兩處皆冪等。
            var channelFailed = false
            if vibrationOn, !haptics.warn(level: level, direction: direction),
               !state.nearestSub.contains("震動不可用") {
                state.nearestSub = [state.nearestSub, "震動不可用，請靠聲音與畫面"]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !degradedReasons.contains("震動不可用") {
                    degradedReasons.append("震動不可用")
                }
                channelFailed = true
            }
            if soundOn, Date() >= mutedUntil,
               !sound.warn(level: level, direction: direction),
               !state.nearestSub.contains("警告聲音") {
                let reason = sound.degradationReason
                    ?? "警告聲音不可用，請靠震動與畫面"
                // 音量0 不進顯示；degradedReasons 本體
                // 照進（下方），不因不顯示假裝通道可用。
                let visibleReason = HiddenDegradedDisplay
                    .visibleText(reason)
                if !visibleReason.isEmpty {
                    state.nearestSub = [
                        HiddenDegradedDisplay
                            .visibleText(state.nearestSub),
                        visibleReason]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                }
                if !degradedReasons.contains(reason) {
                    degradedReasons.append(reason)
                }
                channelFailed = true
            }
            // warn 失敗在 publish 橫幅同步之後才知道：補送
            // 含通道失效降級理由的橫幅，不停在未揭露版本。
            if channelFailed { updatePiPWarningBanner() }
        } else if sideTarget != nil, level >= .caution,
                  warnTarget == nil {
            // 走廊外 caution 不再無聲（P1）：非方向性提醒
            // （置中聲＋停下節奏），不給閃避方向；方向鎖保留
            // 至到期（P1-8），走廊目標一幀掉出不重置換向保護。
            expireDirectionLockIfStale()
            if vibrationOn { haptics.warn(level: .caution, direction: "stop") }
            if soundOn, Date() >= mutedUntil {
                sound.warn(level: .caution, direction: "stop")
            }
        } else {
            // 無警告目標（含 danger 階梯過渡期）：兩通道退避
            // 歸零，下一集警告立即發聲；方向鎖保留至自然到期
            // （P1-8 空窗防護：單幀漏偵測清鎖會讓下一幀可
            // 立即反向承諾，與使用者正執行的閃避相衝突）。
            expireDirectionLockIfStale()
            sound.resetGate()
            haptics.resetGate()
        }
    }

    /// 方向鎖裁決（每幀只呼叫一次，顯示/聲音/震動共用回傳值）。
    ///
    /// - 無承諾方向：立即承諾 fresh，鎖固定 1.5 秒。
    /// - fresh 與承諾相同：維持；鎖到期而 fresh 實算仍同向才
    ///   續一期（P1-8 空窗防護）。fresh 每幀實算車道，堵住時
    ///   不會同向，故不會永久鎖死在已堵側。
    /// - fresh 為 stop（鎖定側被堵、兩側皆堵、或距離/橫向未知）：
    ///   立即改 stop，不等鎖到期，並起 0.6 秒短鎖，之後換向
    ///   仍受短鎖與下方遲滯把關（urgent 可不等鎖）。
    /// - fresh 為不同側向：先輸出 stop（新方向意味原側可能已被堵，
    ///   不可繼續叫往原側，也不可單幀翻向）；須連續
    ///   `directionChangeConfirmFrames` 幀同為新方向、且原鎖已到期，
    ///   才承諾新方向並起新的固定鎖。計數在鎖定期內照常累積，
    ///   到期後第一幀同向即可換，不必再等滿 N 幀。
    /// - blocked/stop 打斷側向承諾後（P0）：原側保留在
    ///   directionBeforeStop。回原側可立即重新承諾（使用者
    ///   本就往該側執行、車道已重算）；反向須 stop 停留
    ///   ≥`directionReversalStopDwell` 且新側連續確認滿幀數
    ///   （urgent 2、一般 3）才可承諾，期間一律輸出 stop。
    ///   一幀 blocked 清鎖、次幀立即反向的舊路徑已移除。
    private func resolveAvoidDirection(fresh: String, urgent: Bool = false,
                                       now: Date = Date()) -> String {
        guard let locked = lockedDirection else {
            lockedDirection = fresh
            directionLockUntil = now.addingTimeInterval(Self.directionLockDuration)
            pendingDirection = nil
            pendingDirectionCount = 0
            directionBeforeStop = nil
            directionStopSince = nil
            return fresh
        }
        if fresh == locked {
            pendingDirection = nil
            pendingDirectionCount = 0
            if locked != "stop" {
                directionBeforeStop = nil
                directionStopSince = nil
            }
            // 鎖到期而 fresh 仍同向：重新承諾一期（第2輪A
            // P1-8）。舊版到期後不續鎖，長警告後段方向保護
            // 消失（空窗），翻向只剩計數門檻。fresh 是本幀
            // 車道實算結果，同向續鎖不會把人鎖在已堵側——
            // 堵住時 fresh 會變 stop/反向，不進此分支。
            if now > directionLockUntil {
                directionLockUntil = now.addingTimeInterval(
                    Self.directionLockDuration)
            }
            return locked
        }
        if fresh == "stop" {
            // stop 也起短鎖並保留原側（P0）：stop 後反向
            // 承諾須停留＋連續確認，不可次幀直接翻向。
            transitionDirectionLockToStop(now: now)
            return "stop"
        }
        if locked == "stop", fresh == directionBeforeStop {
            // stop 過渡後回原側：車道已重算、使用者本就往
            // 該側執行，立即重新承諾，不必等確認幀。
            lockedDirection = fresh
            directionLockUntil = now.addingTimeInterval(
                Self.directionLockDuration)
            pendingDirection = nil
            pendingDirectionCount = 0
            directionBeforeStop = nil
            directionStopSince = nil
            return fresh
        }
        if pendingDirection == fresh,
           now.timeIntervalSince(pendingDirectionAt) <= 0.8 {
            pendingDirectionCount += 1
        } else {
            pendingDirection = fresh
            pendingDirectionCount = 1
        }
        pendingDirectionAt = now
        // 急迫度分級（P1）：danger 近距離換向只需 2 幀確認且
        // 不等鎖到期；一般 caution 維持 3 幀＋鎖到期。
        // P0 例外：stop 過渡後反向（locked=stop 且 fresh 與
        // 原側相反）不看鎖到期、urgent 也不豁免停留——須
        // stop 已停留 ≥0.3 秒且連續確認滿幀數，期間輸出
        // stop，讓使用者先停下再反向。
        let needed = urgent ? 2 : Self.directionChangeConfirmFrames
        let reversingAfterStop = locked == "stop"
            && directionBeforeStop != nil
            && fresh != directionBeforeStop
        let stopDwellMet = directionStopSince.map {
            now.timeIntervalSince($0)
                >= Self.directionReversalStopDwell
        } ?? false
        if pendingDirectionCount >= needed,
           reversingAfterStop
               ? stopDwellMet
               : (urgent || now > directionLockUntil) {
            lockedDirection = fresh
            directionLockUntil = now.addingTimeInterval(Self.directionLockDuration)
            pendingDirection = nil
            pendingDirectionCount = 0
            directionBeforeStop = nil
            directionStopSince = nil
            return fresh
        }
        return "stop"
    }

    /// 方向鎖轉 stop 過渡（P0）：blocked/設定變更/fresh=stop
    /// 打斷側向承諾時呼叫，取代舊 clearDirectionLock 清鎖。
    /// 保留原側與最早 stop 起始時刻供反向停留判定；連續
    /// blocked 只延長短鎖、不重置停留起算。無側向承諾時
    /// 不製造 stop 鎖，首個可信方向仍可立即承諾。
    private func transitionDirectionLockToStop(now: Date = Date()) {
        if let locked = lockedDirection, locked != "stop" {
            directionBeforeStop = locked
            directionStopSince = now
        } else if lockedDirection == nil {
            directionBeforeStop = nil
            directionStopSince = nil
            pendingDirection = nil
            pendingDirectionCount = 0
            pendingDirectionAt = .distantPast
            return
        }
        lockedDirection = "stop"
        directionLockUntil = max(directionLockUntil,
                                 now.addingTimeInterval(0.6))
        pendingDirection = nil
        pendingDirectionCount = 0
        pendingDirectionAt = .distantPast
    }

    private func clearDirectionLock() {
        lockedDirection = nil
        directionLockUntil = .distantPast
        pendingDirection = nil
        pendingDirectionCount = 0
        pendingDirectionAt = .distantPast
        directionBeforeStop = nil
        directionStopSince = nil
    }

    /// 方向鎖空窗防護（P1-8）：警告暫停/掉幀/走廊外期間只清
    /// 待確認計數，鎖本身保留至到期才清；到期後才允許全新
    /// 承諾。stop() 仍用 clearDirectionLock 全清；blocked/
    /// 設定變更改走 transitionDirectionLockToStop（P0）。
    private func expireDirectionLockIfStale(now: Date = Date()) {
        // 1 幀間隙不清 pending（第5輪P1）：警告短暫掉幀
        // 後換向確認進度保留 0.8 秒，逾時才清；鎖本身
        // 保留至到期（原 P1-8 語意）。
        if now.timeIntervalSince(pendingDirectionAt) > 0.8 {
            pendingDirection = nil
            pendingDirectionCount = 0
        }
        if now > directionLockUntil {
            lockedDirection = nil
            directionLockUntil = .distantPast
            // 反向過渡紀錄隨鎖到期一併清（P0）：不可留
            // beforeStop 在無鎖狀態，否則次幀全新承諾與
            // 殘留紀錄語意不一致。
            directionBeforeStop = nil
            directionStopSince = nil
        }
    }

    /// 閃避方向：以車道區間檢查，不把人導向另一障礙。
    /// 閃避車道 = 目標區間 [lat−halfWidth, lat+halfWidth] 外側
    /// 緊鄰的 0.7m 寬通道（人寬＋餘裕）；該通道與任何相關距離
    /// 內障礙物的區間重疊即視為被堵。舊版只看其他障礙中心點
    /// 在哪一側，寬車中心在左、車身已侵入右車道時仍叫人往右。
    /// 車道中心超過 ±1.8m 不導（閃太遠可能進車道/未知區域），
    /// 兩側皆堵或不可達 → stop。走廊外目標不觸發閃避
    /// （publish 只對走廊內目標呼叫，此處再守一次）。
    private func avoidDirection(target: Obstacle, all: [Obstacle],
                                frameTilt: Double? = nil,
                                frameRoll: Double? = nil,
                                laneBlockedLeft: Bool = false,
                                laneBlockedRight: Bool = false) -> String {
        // blocksAhead 前方阻擋不給閃避方向（第5輪整合）；
        // 無實測 coasting 目標同樣不給（假方向防護，publish
        // 已擋，此處再守一次）。
        guard !target.blocksAhead, !target.coastUncertain,
              target.inCorridor,
              let lat = target.lat, lat.isFinite else { return "stop" }
        let laneHalf = 0.40
        // 車道可見範圍用幀姿態（第5輪P1），不用 publish
        // 當下姿態——障礙 lat 是幀座標系算的。
        let useTilt = frameTilt ?? tiltDeg
        let useRoll = frameRoll ?? rollDeg
        guard useTilt.isFinite, useRoll.isFinite else { return "stop" }
        let targetHalf = target.halfWidth
            + (target.widthTruncated ? 0.4 : 0)
            + target.latUncertainty
        // 橫向裁切往裁切側延伸（第5輪整合）：lat 是界，
        // 車道中心須離裁切側區間更遠。
        let targetHalfLeft = targetHalf
            + (target.clippedLeft ? 0.4 : 0)
        let targetHalfRight = targetHalf
            + (target.clippedRight ? 0.4 : 0)
        let visibleMargin = target.widthTruncated ? 0.25 : 0.15
        let targetDist = target.dist ?? 1.2
        // 車道淨空評分（第5輪P1 二值判定/只查相鄰車道）：
        // 在每側搜尋多個候選中心（間隙 0.25 起、步進
        // 0.15、中心 ≤1.8m），以最小淨空（對障礙區間與
        // 可見邊緣）評分，取最佳者；相鄰車道被堵但外側
        // 車道淨空足夠時不再一律 stop（方向常為 stop 修復）。
        // 可見性驗整條近身路徑（P0-2/3）：在多個前進距離
        // 平面驗車道區間（近處側邊盲區擋方向），不只驗
        // 目標距離平面；裁切目標 dist 是上限，驗到 0.6m
        // 近平面且用完整車道寬（不內插縮小）。
        func laneScore(center: Double) -> Double? {
            guard abs(center) <= 1.8, center.isFinite else { return nil }
            var planes: [Double] = [0.8, 1.2, 1.8, 2.5, 3.5]
                .filter { $0 < targetDist }
            planes.append(max(targetDist, 0.6))
            planes.append(targetDist + 1.0)  // 穿越後仍須可見
            var minClearance = Double.greatestFiniteMagnitude
            for d in planes {
                guard let range = geometrySnapshot()
                    .visibleLatRangeM(atForwardM: d,
                                      tiltDeg: useTilt,
                                      rollDeg: useRoll)
                else { return nil }
                // 路徑內插：近處車道中心按比例靠近走廊；
                // 裁切/貼臉目標實際距離未知，用完整中心。
                let frac = (target.distIsUpperBound || target.tooClose)
                    ? 1.0
                    : min(1.0, d / max(targetDist, 0.6))
                let c = center * frac
                let lo = c - laneHalf, hi = c + laneHalf
                if d < targetDist, !target.distIsUpperBound {
                    // 近身路徑平面：車道中心線須可見（近處
                    // 側邊盲區擋方向，P0-2）；全寬在此平面
                    // 必然超出窄 hfov，要求全寬等於永遠
                    // stop，改以中心線＋障礙淨空把關，殘留
                    // 見報告。目標/穿越平面仍驗全寬。
                    guard c >= range.left, c <= range.right
                    else { return nil }
                    minClearance = min(minClearance,
                                       c - range.left,
                                       range.right - c)
                } else {
                    guard lo >= range.left + visibleMargin,
                          hi <= range.right - visibleMargin
                    else { return nil }
                    minClearance = min(minClearance,
                                       lo - range.left,
                                       range.right - hi)
                }
            }
            // 障礙淨空：相關距離擴到 target+3m（P1 舊
            // +1.5m 漏掉穿越後緊鄰的障礙）；位置未知者
            // 保守堵全部車道；provisional 同樣擋（P0-1）。
            // 淨空沿路徑依障礙距離內插驗證：車道中心由
            // 0 線性移至 center（到達 targetDist 時完成），
            // 在障礙所在平面以內插中心驗區間。舊版一律用
            // 目標平面 center 驗所有障礙，近處障礙堵住
            // 路徑入口時仍叫往該側（假方向）。
            for o in all where o.id != target.id {
                let relevant = o.tooClose || o.dist == nil
                    || (o.dist ?? 99) <= targetDist + 3.0
                guard relevant else { continue }
                guard let oLat = o.lat, oLat.isFinite else {
                    return nil
                }
                let oHalf = o.halfWidth
                    + (o.widthTruncated ? 0.4 : 0)
                    + o.latUncertainty
                let oLo = oLat - oHalf - (o.clippedLeft ? 0.4 : 0)
                let oHi = oLat + oHalf + (o.clippedRight ? 0.4 : 0)
                // 路徑在障礙平面的車道區間 [pathLo, pathHi]：
                // 已知距離依比例內插；障礙 dist 為上限
                // （真實更近、位移更少）時取 0→內插中心的
                // 掃掠區間；距離未知無法內插，取整條掃掠
                // 區間保守驗證。目標 dist 為上限/貼臉時
                // 位移須提前完成，frac=1（同可見性驗證）。
                let pathLo: Double
                let pathHi: Double
                if let oDist = o.dist, oDist.isFinite {
                    let frac = (target.distIsUpperBound
                                || target.tooClose)
                        ? 1.0
                        : min(1.0, max(0, oDist)
                              / max(targetDist, 0.6))
                    let c = center * frac
                    if o.distIsUpperBound {
                        pathLo = min(0, c) - laneHalf
                        pathHi = max(0, c) + laneHalf
                    } else {
                        pathLo = c - laneHalf
                        pathHi = c + laneHalf
                    }
                } else {
                    pathLo = min(0, center) - laneHalf
                    pathHi = max(0, center) + laneHalf
                }
                let gap = max(pathLo - oHi, oLo - pathHi)
                // 車道間隙至少 0.25m（舊 0.1 不足，P1）：
                // gap<0.25 視為被堵，否則計入淨空評分。
                guard gap >= 0.25 else { return nil }
                minClearance = min(minClearance, gap)
            }
            // 離走廊越遠扣分（閃太遠進未知區域的風險）。
            return minClearance - abs(center) * 0.10
        }
        func bestLane(side: Double) -> Double? {
            var best: Double? = nil
            var gap = 0.25
            while gap <= 1.0 {
                let sideHalf = side < 0
                    ? targetHalfLeft : targetHalfRight
                let center = lat + side
                    * (sideHalf + laneHalf + gap)
                if let score = laneScore(center: center) {
                    if best == nil || score > best! { best = score }
                }
                gap += 0.15
            }
            return best
        }
        // 分車道覆蓋不足只擋該側（整合接線）：不足側
        // 車道不可判淨空、評分直接 nil，另一側照常評分
        // 給方向；兩側皆不足自然回 stop。
        let leftScore = laneBlockedLeft ? nil : bestLane(side: -1)
        let rightScore = laneBlockedRight ? nil : bestLane(side: 1)
        if abs(lat) <= 0.15 {
            switch (leftScore, rightScore) {
            case let (l?, r?): return l >= r ? "left" : "right"
            case (_?, nil): return "left"
            case (nil, _?): return "right"
            case (nil, nil): return "stop"
            }
        }
        // 目標偏一側優先反側；反側全堵就停，不往目標側
        // 擠（淨空評分再高也不穿越目標區間）。
        if lat > 0.15 { return leftScore != nil ? "left" : "stop" }
        return rightScore != nil ? "right" : "stop"
    }

    private func avoidText(direction: String?) -> String {
        switch direction {
        case "left": return "請往左閃避"
        case "right": return "請往右閃避"
        default: return "請停下，確認左右再走"
        }
    }

    private func applyNotReady(_ reason: String) {
        nearestSrcBoxBottomClipped = false
        let next = WarningState(level: .notReady,
                                bannerText: "⚠ \(reason)，無法確認前方是否安全",
                                nearestArrow: "?", nearestTitle: "無法確認前方",
                                nearestDistance: "", nearestSub: reason,
                                gateReady: false, modeLabel: "未就緒")
        // 同因真去重：逐 Published 欄位同值不重寫——舊版
        // 只去重 state，degradedReasons/obstacles 等每幀
        // 重寫觸發 SwiftUI/bridge 空轉、主執行緒被堵，
        // 且 state 年齡錨點不可被刷新洗白（P0 #7）。
        var changed = false
        if state.level != .notReady || state.bannerText != next.bannerText {
            state = next; changed = true
        }
        if degradedReasons != [reason] {
            degradedReasons = [reason]; changed = true
        }
        if directionBlockedReasons != [reason] {
            directionBlockedReasons = [reason]; changed = true
        }
        if warnTargetId != nil { warnTargetId = nil; changed = true }
        if nearestId != nil { nearestId = nil; changed = true }
        if !obstacles.isEmpty { obstacles = []; changed = true }
        if sideWalls.left.hasWall || sideWalls.right.hasWall {
            sideWalls = SideWallDetector.Pair(); changed = true
        }
        if changed {
            updatePiPWarningBanner()   // 未就緒同步浮窗
        }
        expireDirectionLockIfStale()   // P1-8：未就緒不立即清鎖
        // P0 #9：相機中斷/陀螺儀停/偵測中斷/推論失敗/模型未載入都經
        // 此處轉入未就緒，發一次低音雙聲+長鈍震；watchdog 與推論
        // 失敗重複呼叫不重發。使用者已停止後遲到的呼叫不發（內把關）。
        signalPausedIfNeeded()
    }

    // MARK: - 暫停/恢復非視覺訊號（P0 #9）

    /// 送達確認失敗回報（第4輪C P0-2）：通道排程成功但
    /// 實際沒響/被截斷。撤銷該通道送達紀錄，後續幀/
    /// watchdog 只重播失敗通道；已停止（切背景後）不重播，
    /// 回前景重新啟動以橫幅呈現。恢復訊號失敗時恢復
    /// latch 與待發時刻，下一幀補發，不假裝已通知恢復。
    private func signalDeliveryFailed(_ kind: WarningSignalKind,
                                      haptic: Bool) {
        // 第5輪整合：移除 guard isRunning——背景 stop 後的
        // 失敗回報不可丟棄，否則 latch 假送達。運行中清
        // 該通道送達＋標 undelivered，後續幀/watchdog
        // 補發；背景期間更新 backgroundPendingSignal，
        // 回前景 start 還原後由 publish 穩定補發恢復，
        // 通道重開/取消靜音時 retryPendingPauseResumeSignals
        // 立即補發。使用者主動停止後無 pending，只清紀錄
        // 不補發（停止是使用者自己的動作）。
        switch kind {
        case .paused:
            if haptic { pausedHapticDelivered = false }
            else { pausedSoundDelivered = false }
            pausedUndelivered = true
            lastPausedSignalAttemptAt = .distantPast
            if var pending = backgroundPendingSignal {
                if haptic { pending.pausedHaptic = false }
                else { pending.pausedSound = false }
                pending.undelivered = true
                pending.active = true
                backgroundPendingSignal = pending
            }
        case .resumed:
            if haptic { resumeHapticDelivered = false }
            else { resumeSoundDelivered = false }
            pausedSignalActive = true
            if resumePendingSince == nil {
                resumePendingSince = Date().addingTimeInterval(-0.8)
            }
            lastResumeSignalAttemptAt = .distantPast
            if var pending = backgroundPendingSignal {
                if haptic { pending.resumeHaptic = false }
                else { pending.resumeSound = false }
                pending.active = true
                pending.undelivered = true
                backgroundPendingSignal = pending
            }
        }
    }

    /// 通道開啟/取消靜音當下立即補發未送達訊號（第4輪A
    /// P1-3）：舊版只重置節流、等下一幀 publish/watchdog
    /// 驅動，無幀（相機停擺）時補發永遠不來。仍暫停中補
    /// 暫停訊號；已恢復（gateReady）走恢復穩定判定補恢復。
    private func retryPendingPauseResumeSignals() {
        guard isRunning,
              pausedSignalActive || pausedUndelivered else { return }
        if state.gateReady {
            signalResumedIfStable(
                warnTargetPresent: state.level >= .caution,
                degradedPresent: !degradedReasons.isEmpty
                    || state.level == .degraded)
        } else {
            signalPausedIfNeeded()
        }
    }

    /// 轉入暫停/未就緒只發一次：低音雙聲（330→247 Hz）+ 兩下長鈍震。
    /// 開關語意與警告通道一致：靜音/關警告聲音只擋聲音，關震動只擋
    /// 震動；兩者皆關時沉默是使用者選擇，橫幅仍誠實標示降級原因。
    /// 逐通道送達（P0-2）：啟用通道各自記送達，失敗/關閉/
    /// 靜音的通道開啟後只補發該通道，已送達者不重發。
    private func signalPausedIfNeeded() {
        resumePendingSince = nil   // 待發恢復作廢，仍處於暫停
        guard isRunning else { return }
        let now = Date()
        let needsHaptic = vibrationOn && !pausedHapticDelivered
        let needsSound = soundOn && now >= mutedUntil
            && !pausedSoundDelivered
        guard needsHaptic || needsSound else {
            // 啟用通道都已送達：latch 維持、undelivered 清除。
            // 全關/靜音且從未送達：標 undelivered，通道開啟
            // 後補發暫停、或恢復時補發恢復，不兩頭沉默。
            pausedUndelivered = !pausedSignalActive
            return
        }
        // 未送達重試節流（第2輪A P1-19）：watchdog/傾角幀可
        // 0.25 秒呼叫一次，重試間隔至少 2 秒，不轟炸通道；
        // 取消靜音/開啟通道/送達失敗回報會重置節流立即補發。
        guard now.timeIntervalSince(lastPausedSignalAttemptAt) >= 2
        else {
            // 節流期間的暫停不可遺失（latch 語意）：標記未
            // 送達，後續幀/watchdog 節流到期補發；若節流內
            // 就恢復，恢復訊號亦會因 undelivered 而補發，
            // 不會兩頭都沉默。
            pausedUndelivered = true
            return
        }
        lastPausedSignalAttemptAt = now
        // P0-11：只有真的送達才 latch。靜音/雙通道關/播放失敗時
        // 不 latch，後續幀（applyNotReady/傾角分支/watchdog）
        // 重試，使用者取消靜音或開啟通道後補發，不假裝已通知。
        if needsHaptic {
            pausedHapticDelivered = haptics.signalPaused()
        }
        if needsSound {
            pausedSoundDelivered = sound.signalPaused()
        }
        // 本通道已收到暫停：其恢復送達紀錄作廢，下次恢復
        // 必須再發，不被上一輪紀錄吞掉（逐通道旗標互斥）。
        if pausedHapticDelivered { resumeHapticDelivered = false }
        if pausedSoundDelivered { resumeSoundDelivered = false }
        sound.resetGate()
        haptics.resetGate()
        let anyDelivered = (vibrationOn && pausedHapticDelivered)
            || (soundOn && pausedSoundDelivered)
        let allEnabledDelivered = !needsHaptic || pausedHapticDelivered
        let soundDone = !needsSound || pausedSoundDelivered
        if anyDelivered {
            pausedSignalActive = true
            lastResumeSignalAttemptAt = .distantPast
        }
        pausedUndelivered = !(allEnabledDelivered && soundDone)
            || !anyDelivered
    }

    /// 恢復只發一次：gateReady 連續穩定 0.8 秒後發上升雙聲
    /// （440→660 Hz）+ 一下短震。穩定門檻防推論成敗交替/傾角邊界
    /// 抖動時暫停↔恢復訊號轟炸；穩定期間再轉入暫停，
    /// signalPausedIfNeeded 會取消待發恢復且不重發暫停訊號。
    /// 穩定當下正有 caution/danger 目標時不疊加恢復訊號：警告聲震
    /// 本身已證明偵測恢復，疊加只會遮蔽方向警告。
    /// degraded（深度過期/盲區/fps<3/未校準等）時不發恢復訊號：
    /// 保護未真正恢復，發上升雙聲+短震是假宣稱。改沉默＋畫面
    /// 降級橫幅；latch 保留、穩定計時歸零，待 degraded 全清後
    /// 重新連續穩定 0.8 秒才發，不被舊計時偷跑。
    private func signalResumedIfStable(warnTargetPresent: Bool,
                                       degradedPresent: Bool) {
        guard pausedSignalActive || pausedUndelivered else { return }
        if degradedPresent {
            resumePendingSince = nil
            return
        }
        let now = Date()
        guard let since = resumePendingSince else {
            resumePendingSince = now
            return
        }
        guard now.timeIntervalSince(since) >= 0.8 else { return }
        // 警告目標在場時不疊加、也不清 latch（P0-11）：警告解除
        // 後下一幀補發恢復訊號，不被警告吞掉。
        guard !warnTargetPresent else { return }
        // latch 語意（第3輪整合＋第4輪C逐通道）：恢復訊號
        // 啟用通道都送達才清 latch。未送達保留 latch 與
        // resumePendingSince，節流 2 秒只重播失敗通道；
        // 通道開啟/取消靜音/送達失敗回報重置節流補發。
        // 重試期間再轉暫停，signalPausedIfNeeded 取消待發
        // 恢復（latch 仍在，不重發暫停——使用者尚未收到
        // 恢復，認知仍是暫停）。
        let needsHaptic = vibrationOn && !resumeHapticDelivered
        let needsSound = soundOn && now >= mutedUntil
            && !resumeSoundDelivered
        guard needsHaptic || needsSound else {
            // 啟用通道都已送達（或全關/靜音）：清 latch。
            // 關閉/靜音通道日後開啟不補發恢復——屆時狀態
            // 已是偵測中，橫幅/警告聲震即為證明。
            pausedSignalActive = false
            pausedUndelivered = false
            pausedHapticDelivered = false
            pausedSoundDelivered = false
            resumeHapticDelivered = false
            resumeSoundDelivered = false
            resumePendingSince = nil
            lastPausedSignalAttemptAt = .distantPast
            return
        }
        guard now.timeIntervalSince(lastResumeSignalAttemptAt) >= 2
        else { return }
        lastResumeSignalAttemptAt = now
        if needsHaptic {
            resumeHapticDelivered = haptics.signalResumed()
        }
        if needsSound {
            resumeSoundDelivered = sound.signalResumed()
        }
        // 本通道已收到恢復：其暫停送達紀錄作廢，下次暫停
        // 必須再發，不被上一輪紀錄吞掉。
        if resumeHapticDelivered { pausedHapticDelivered = false }
        if resumeSoundDelivered { pausedSoundDelivered = false }
        let hapticDone = !needsHaptic || resumeHapticDelivered
        let soundDone = !needsSound || resumeSoundDelivered
        if hapticDone && soundDone {
            pausedSignalActive = false
            pausedUndelivered = false
            pausedHapticDelivered = false
            pausedSoundDelivered = false
            resumeHapticDelivered = false
            resumeSoundDelivered = false
            resumePendingSince = nil
            // 下一次暫停立即發，不被本次暫停的嘗試節流吞掉。
            lastPausedSignalAttemptAt = .distantPast
        }
    }
}
