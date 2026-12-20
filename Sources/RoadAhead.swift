import Foundation
import CoreLocation

/// Overpass 前方車行路面（階段0：只查、只畫、視覺提醒膠囊）。
/// 安全紅線：本層 display-only，永不影響警告等級/方向/綠燈，
/// 永不壓制視覺警告；6–10m 為未偵測區，空白≠安全。
/// 開關預設關；開啟且偵測中才定位與連網，座標四捨五入
/// 小數5位（約1.1m）送 Overpass，不附帳號/裝置ID，不存軌跡。
enum RoadAhead {
    enum Parameters {
        static let queryRadiusM = 30.0
        static let displayRoadM = 10.0
        // 顯示多邊形裁剪範圍（與 JS 契約 lat/fwd 上下限同值）：
        // 真多邊形裁剪到此矩形，禁止逐點 clamp——長斜段遠角
        // 被逐點拉回界內會畫成貼腳邊大三角形/退化線。
        static let displayLatM = 10.0
        static let displayFwdMinM = -0.5
        static let visionRangeM = 6.0
        // 降頻：最小間隔8→12s（上限5次/分）、移動觸發
        // 12→15m。查詢半徑30m，移動15m時前方仍有15m
        // 覆蓋>顯示10m，不犧牲顯示範圍換頻率；靜止靠
        // cacheTTL 60s重查（1次/分）。GPS抖動門檻見
        // effectiveMoveTriggerM（精度差時觸發距離放大）。
        static let queryMoveTriggerM = 15.0
        static let queryMoveTriggerMaxM = 18.0
        static let queryMinIntervalS = 12.0
        // 失敗退避/熔斷：指數退避10→20→40…上限300s，
        // 連敗≥3熔斷（等待至少60s，之後單次探測，
        // 成功才閉合）；Retry-After一律夾在300s內，
        // 伺服器給天文數字不得把查詢永久凍結。
        static let backoffBaseS = 10.0
        static let backoffMaxS = 300.0
        static let retryAfterMaxS = 300.0
        static let circuitOpenStreak = 3
        static let circuitOpenMinS = 60.0
        static let roadEnterM = 9.5
        static let roadExitM = 10.5
        static let roadHoldS = 3.0
        static let corridorHalfM = 0.9
        // 擦邊門檻：中心線與路面交集長度至少0.5m才
        // 觸發，只擦到路面角落（交集更短）不報；真正
        // 橫跨的路交集至少約路寬（≥2m），不被此擋下。
        static let centerlineMinOverlapM = 0.5
        // 角度遲滯（5°帶）：朝向抖動跨35°/55°硬邊界
        // 不再閃爍。淺角（<35°）已觸發者角度升到40°才
        // 解除；橫切（≥55°）已觸發者退到50°才解除。
        static let shallowMaxDeg = 35.0
        static let shallowExitDeg = 40.0
        static let crossEnterDeg = 55.0
        static let crossExitDeg = 50.0
        // 斜交入廊放寬：原要求多邊形完整橫跨走廊±0.9m，
        // 短段/T字路口/節點切段只進到走廊中線就被漏掉。
        // 改為與走廊重疊≥0.9m（半個走廊寬，即自任一側
        // 至少觸及中線）即入廊；只擦邊（重疊<0.9）仍不觸發。
        // 已入廊者重疊退到0.45m才解除（遲滯）。
        static let diagonalEnterOverlapM = 0.9
        static let diagonalExitOverlapM = 0.45
        // 精度門檻與幾何尺度匹配：走廊半寬0.9m、顯示10m，
        // GPS誤差>5m或朝向誤差>15°時多邊形位置不可信，
        // 只給方向性提示、不畫精確多邊形。門檻帶遲滯：
        // 進入用 5m/15°（原定案不變），退出放寬到
        // 6.5m/20°，避免誤差在門檻邊抖動時多邊形與
        // 膠囊逐幀閃爍；車路同理進入9.5m、退出10.5m。
        static let gpsExtendMaxAccuracyM = 5.0
        static let gpsExitAccuracyM = 6.5
        static let headingExtendMaxAccuracyDeg = 15.0
        static let headingExitAccuracyDeg = 20.0
        static let gpsQueryMaxAccuracyM = 20.0
        static let locExpiryS = 5.0
        static let headingExpiryS = 5.0
        // 統一新鮮度窗：State.updatedUptime 是最舊輸入
        // （定位/朝向）錨點、不是發布時刻，下游（WebBridge/
        // PiP）一律以本常數自錨點起算。輸入過期5s只留1s
        // 傳遞寬限在同一窗內，總壽命≤6s，不再5+6疊加11s。
        // 地圖快取60s（cacheTTLS）是靜態地圖另一層，
        // 投影位置仍由錨點把關。
        static let freshnessWindowS = 6.0
        // course↔羅盤遲滯：速度下界（speed−speedAccuracy）
        // ≥1.2 m/s 且持續1s才切 course；上界（speed+
        // speedAccuracy）<0.7 或速度無效即退回羅盤。
        // speedAccuracy>0.8 視為速度不可信，不切 course。
        static let courseEnterSpeedMps = 1.2
        static let courseExitSpeedMps = 0.7
        static let courseEnterSustainS = 1.0
        static let courseMaxSpeedAccuracyMps = 0.8
        static let courseMaxAccuracyDeg = 45.0
        // 只有磁北（trueHeading 無效）時未做磁偏修正：
        // 磁偏全球可達數十度，把不確定度灌入 heading
        // accuracy，確保不進精確多邊形/距離門檻（進15°/
        // 退20°皆跨不過），只剩方向性提示。真北不加。
        static let magneticDeclinationUncertaintyDeg = 25.0
        // 統一快取 TTL：顯示可用期限與靜止重查期限同一個值，
        // 不再有 60s 已過期、120s 才准重查的死區。
        static let cacheTTLS = 60.0
        // 空間有效半徑 = 查詢半徑30 - 顯示範圍10：離查詢中心
        // 超過此距離，前方10m已超出查詢覆蓋，舊幾何判 noRoad
        // 是假的（沒查過那裡），須判過期等待重查。
        static let cacheValidRadiusM = 20.0
        static let maxSegments = 24
        // 資源上限（第18項）：Overpass 回應/幾何不得無界
        // 進 MainActor。maxsize 已限 2MiB，本地再驗一次
        // （備援站/代理不保證守 maxsize）；elements/ways/
        // 每way點數/總點數全封頂，parse 在背景佇列做，
        // evaluate 只掃封頂後的幾何。截斷優先保留離查詢
        // 中心近的 way（parse 依最近點距離排序後才套上限），
        // 被截的只可能是遠處幾何，display-only 降級。
        static let maxResponseBytes = 2_097_152
        static let maxElements = 512
        static let maxWays = 256
        static let maxPointsPerWay = 256
        static let maxTotalPoints = 8_192
        // 幾何保留半徑：查詢30m＋快取空間有效20m 內
        // 前方10m 覆蓋所需；半徑外點只留進出邊界鄰點，
        // 長 way 全程點列不整串留著反覆投影。
        static let keepRadiusM = 60.0
        // evaluate 候選段上限：收集途中定期只留最近
        // maxSegments 段，候選陣列與排序成本有界。
        static let maxCandidateSegments = 512
    }

    /// 熱/低電量降載參數（第18項）：本層 display-only，
    /// 降載順序先砍自己的 GPS 精度/查詢頻率/recompute
    /// 頻率，把熱預算留給偵測警告；critical 直接停
    /// 定位與查詢、縮回 6m 並明示，不默默凍結舊投影。
    /// headingFilter 維持 None（羅盤便宜、filter 會假
    /// 過期，見 ensureManager），CPU 靠 recompute 節流；
    /// distanceFilter 維持 None（抑制回呼會假定位過期），
    /// GPS 耗電靠 desiredAccuracy 分級＋critical 停更。
    struct LoadParams: Equatable, Sendable {
        var recomputeIntervalS: Double
        var queryMinIntervalS: Double
        var desiredAccuracyM: Double  // CLLocationAccuracy 值
        var pausesAutomatically: Bool
        var suspended: Bool           // critical：停定位/查詢
        var label: String
    }

    static func loadParams(
        thermal: ProcessInfo.ThermalState,
        lowPower: Bool) -> LoadParams {
        switch thermal {
        case .critical:
            return LoadParams(
                recomputeIntervalS: 2.0,
                queryMinIntervalS: .infinity,
                desiredAccuracyM: kCLLocationAccuracyHundredMeters,
                pausesAutomatically: true,
                suspended: true, label: "thermal-critical")
        case .serious:
            return LoadParams(
                recomputeIntervalS: 1.0,
                queryMinIntervalS: max(
                    Parameters.queryMinIntervalS
                        * (lowPower ? 4 : 3),
                    lowPower ? 45 : 30),
                desiredAccuracyM: lowPower
                    ? kCLLocationAccuracyHundredMeters
                    : kCLLocationAccuracyNearestTenMeters,
                pausesAutomatically: true,
                suspended: false,
                label: lowPower ? "thermal-serious+lowpower"
                                : "thermal-serious")
        case .fair where !lowPower:
            // fair 常態出現（相機＋推論）：GPS 精度不砍
            // （精確門檻5m），只降 recompute/查詢頻率。
            return LoadParams(
                recomputeIntervalS: 0.35,
                queryMinIntervalS:
                    Parameters.queryMinIntervalS * 1.5,
                desiredAccuracyM: kCLLocationAccuracyBest,
                pausesAutomatically: false,
                suspended: false, label: "thermal-fair")
        default:
            if lowPower {
                return LoadParams(
                    recomputeIntervalS: 0.5,
                    queryMinIntervalS: max(
                        Parameters.queryMinIntervalS * 2, 20),
                    desiredAccuracyM:
                        kCLLocationAccuracyNearestTenMeters,
                    pausesAutomatically: true,
                    suspended: false, label: "lowpower")
            }
            return LoadParams(
                recomputeIntervalS: 0.2,
                queryMinIntervalS: Parameters.queryMinIntervalS,
                desiredAccuracyM: kCLLocationAccuracyBest,
                pausesAutomatically: false,
                suspended: false, label: "nominal")
        }
    }

    /// 主站 + 備援站（皆全球覆蓋的公開 Overpass 實例）。
    /// 失敗才輪替、成功黏住當前站；退避是全域的，
    /// 輪替前必先等完退避，不是拿備援站繞 429 限流。
    static let endpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ]

    /// GPS 抖動門檻：位移須超過定位誤差半徑才算真的
    /// 移動（誤差20m時原12m門檻靜止抖動就狂查）。
    /// 上限18m < cacheValidRadiusM 20m，保證在快取
    /// 空間失效前就觸發重查。
    static func effectiveMoveTriggerM(accuracyM: Double) -> Double {
        guard accuracyM.isFinite, accuracyM >= 0 else {
            return Parameters.queryMoveTriggerM
        }
        return min(max(Parameters.queryMoveTriggerM, accuracyM),
                   Parameters.queryMoveTriggerMaxM)
    }

    /// Retry-After 解析：delta-seconds 與 HTTP-date
    /// （IMF-fixdate / RFC850 / asctime）都收；負值、
    /// NaN、inf、亂字串回 nil；結果夾上限300s，
    /// 過去的日期回 0（下限由 failureWaitS 把關）。
    static func parseRetryAfterS(_ value: String?,
                                 now: Date = Date()) -> Double? {
        guard let raw = value?.trimmingCharacters(
                in: .whitespaces), !raw.isEmpty else { return nil }
        if let secs = Double(raw) {
            guard secs.isFinite, secs >= 0 else { return nil }
            return min(secs, Parameters.retryAfterMaxS)
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in ["EEE, dd MMM yyyy HH:mm:ss zzz",
                        "EEEE, dd-MMM-yy HH:mm:ss zzz",
                        "EEE MMM d HH:mm:ss yyyy"] {
            fmt.dateFormat = pattern
            if let date = fmt.date(from: raw) {
                return min(max(date.timeIntervalSince(now), 0),
                           Parameters.retryAfterMaxS)
            }
        }
        return nil
    }

    /// 失敗等待秒數：指數退避（10×2^(streak-1)，夾
    /// 300s）+ 0–25% 抖動避免多裝置同步重試；連敗
    /// ≥3熔斷至少等60s。429 尊重 Retry-After 但
    /// 下限60s（沒給也等60）、上限300s；其他狀態
    /// （如503）給 Retry-After 也尊重、不低於退避值。
    /// jitter01 由呼叫端注入隨機值，純函式可測。
    static func failureWaitS(code: Int, retryAfterS: Double?,
                             streak: Int,
                             jitter01: Double) -> Double {
        let n = max(streak, 1)
        var wait = min(Parameters.backoffMaxS,
                       Parameters.backoffBaseS
                           * pow(2.0, Double(min(n, 6) - 1)))
        if n >= Parameters.circuitOpenStreak {
            wait = max(wait, Parameters.circuitOpenMinS)
        }
        let j = jitter01.isFinite
            ? min(max(jitter01, 0), 1) : 0
        wait += wait * 0.25 * j
        if code == 429 {
            wait = max(wait, min(max(retryAfterS ?? 60, 60),
                                 Parameters.retryAfterMaxS))
        } else if let retryAfterS, retryAfterS.isFinite {
            wait = max(wait, min(max(retryAfterS, 0),
                                 Parameters.retryAfterMaxS))
        }
        return min(wait, Parameters.backoffMaxS)
    }

    /// 哪些失敗值得換站：傳輸錯誤(0)、200但內容不可用
    /// （remark/解析失敗，該站過載）、408/429/5xx。
    /// 其他4xx是查詢本身的問題，換站也一樣，不輪替。
    static func shouldRotateEndpoint(code: Int) -> Bool {
        code == 0 || code == 200 || code == 408
            || code == 429 || code >= 500
    }

    struct Pt: Equatable, Sendable {
        var lat: Double; var fwd: Double
    }
    /// 相對查詢中心 ENU 公尺。具名 struct（非 tuple）
    /// 才能 Sendable：parse 在背景佇列產出、回 MainActor。
    struct ENU: Equatable, Sendable {
        var e: Double; var n: Double
    }
    /// 路寬來源：文案/log 誠實標示，不把推估冒充實測。
    /// rawValue 即 log/DTO 欄位值。
    enum WidthSource: String, Equatable, Sendable {
        case carriageway = "width:carriageway"
        case width
        case estWidth = "est_width"
        case lanes
        case `default`
        case area
        var note: String {
            switch self {
            case .carriageway, .width: return "（路寬依地圖標示）"
            case .estWidth: return "（路寬為地圖推估）"
            case .lanes: return "（路寬依車道數推估）"
            case .default: return "（路寬依道路等級推估）"
            case .area: return "（依地圖路面範圍）"
            }
        }
    }
    struct WidthEstimate: Equatable {
        var widthM: Double
        var source: WidthSource
    }
    struct Segment: Equatable {
        var polygon: [Pt]      // lat右正、fwd前（公尺）
        var nearestM: Double
        var widthSource: WidthSource = .default
        var widthM: Double? = nil  // area 多邊形無單一寬度
    }
    struct State: Equatable {
        // off/waiting/ok/onRoad/noRoad/poorGPS/headingUnknown/error
        var status: String = "off"
        /// 使用者原點在車路面多邊形內（地圖估計）。
        /// 與 nearestRoadM 分離：nearest=0 混同在路上、
        /// 路緣貼腳、斜交走廊側邊重疊三狀態，靠本欄區分；
        /// 平行沿路走（角度過濾不觸發）也靠本欄判定。
        var onRoad: Bool = false
        var displayRangeM: Double = Parameters.visionRangeM
        var segments: [Segment] = []
        var nearestRoadM: Double? = nil
        /// 最近車路的路寬來源（WidthSource rawValue）與
        /// 採用寬度；無車路/area 多邊形時 widthM 為 nil。
        var widthSource: String? = nil
        var nearestWidthM: Double? = nil
        var accuracyM: Double? = nil
        var headingDeg: Double? = nil
        var headingAccuracyDeg: Double? = nil
        var queryStatus: String = "idle"
        // 新鮮度錨點：算出本狀態的最舊輸入時刻（定位/朝向
        // 取小者；純事件狀態如失敗/等待為事件時刻）。
        // 發布、節流補送都不得重蓋章，否則舊投影被洗成新鮮。
        var updatedUptime: TimeInterval = 0
        var statusText: String = "前方車路：關閉"
        static let off = State()
    }

    struct Way: Sendable {
        var id: Int64
        var highway: String
        var widthM: Double
        var enu: [ENU]  // 相對查詢中心公尺，點數 parse 封頂
        var isArea: Bool = false  // area:highway 路面多邊形真寬度
        var widthSource: WidthSource = .default
    }

    /// 角度遲滯狀態：每中心線路段一筆。鍵含 OSM id、段序與
    /// 端點指紋（相對查詢中心，量化0.1m）：使用者移動/轉向
    /// 不變鍵；重查換中心或幾何改變即新鍵、重新以進門檻判定。
    struct SegmentKey: Hashable {
        var id: Int64
        var index: Int
        var ax: Int; var ay: Int; var bx: Int; var by: Int
    }
    enum AngleMode { case shallow, diagonal, cross }

    /// 遲滯轉移：回傳本輪模式，nil=不入廊。overlapM 為路面
    /// 多邊形與走廊 ±0.9m 的 lat 重疊寬（<0=未入廊）。
    /// shallow（<35°）：重疊≥0 即入候選（最近邊由中心線交集把關），
    /// 已入廊者角度升至40°才解除，不因跨35°被斜交規則踢掉。
    /// diagonal（35–55°）：進須重疊≥0.9m，已入廊者重疊
    /// 退到0.45m才解除。
    /// cross（≥55°）：重疊≥0 即入廊，已入廊者退到50°才
    /// 解除；退下時重疊達0.9m則降 diagonal 繼續，否則
    /// 解除（須重新達55°或重疊0.9才再進，形成遲滯環）。
    static func nextAngleMode(prev: AngleMode?, angleDeg: Double,
                              overlapM: Double) -> AngleMode? {
        let eps = 1e-9
        if angleDeg >= Parameters.crossEnterDeg, overlapM >= -eps {
            return .cross
        }
        if prev == .cross,
           angleDeg >= Parameters.crossExitDeg, overlapM >= -eps {
            return .cross
        }
        if angleDeg < Parameters.shallowMaxDeg, overlapM >= -eps {
            return .shallow
        }
        if prev == .shallow,
           angleDeg < Parameters.shallowExitDeg, overlapM >= -eps {
            return .shallow
        }
        if prev == .diagonal,
           overlapM >= Parameters.diagonalExitOverlapM - eps {
            return .diagonal
        }
        if overlapM >= Parameters.diagonalEnterOverlapM - eps {
            return .diagonal
        }
        return nil
    }

    /// 無標籤時的等級預設寬：原預設與法規下限推估取最大值
    /// （Howard 定案）。法規下限：trunk 13（2車道×2向×3.25）、
    /// primary 12（4×3.0）、secondary 10（(3.0+2.0)×2）、
    /// tertiary/unclassified/service 5.6（2×2.8）、
    /// residential/living_street 3.5–4。_link 是匝道非主線，
    /// 取所屬等級半寬、下限 4.5m，避免主線全寬高估。
    static func defaultWidth(highway: String) -> Double {
        switch highway {
        case "trunk": return 13
        case "primary": return 12
        case "secondary": return 10
        case "tertiary": return 7
        case "unclassified", "service": return 5.6
        case "residential": return 4.5
        case "living_street": return 4
        case "trunk_link": return 6.5
        case "primary_link": return 6
        case "secondary_link": return 5
        case "tertiary_link": return 4.5
        default: return 4.5
        }
    }

    /// 法規車道寬下限：快速 3.25m、主要/次要 3.0m、
    /// 服務 2.8m；未明定等級（tertiary 以下）取 2.8m。
    static func laneWidth(highway: String) -> Double {
        switch highway {
        case "trunk", "trunk_link": return 3.25
        case "primary", "primary_link",
             "secondary", "secondary_link",
             "tertiary", "tertiary_link": return 3.0
        default: return 2.8
        }
    }

    // 路寬合理範圍：超出視為標籤錯誤往下 fallback，
    // 不再 clamp 到 25m 靜默低估寬路（近緣報太遠）、
    // 也不把 1m/600m 這類錯誤值夾成假寬度。
    static let minPlausibleWidthM = 1.8
    static let maxPlausibleWidthM = 60.0
    static let maxPlausibleLanes = 16

    /// 單向車道面：oneway（含 -1 反向單行）、分隔雙向
    /// 各自一條 way（dual_carriageway/divided）、圓環。
    /// 這類 way 只代表一個方向的車道面，雙向預設寬
    /// 直接套用會雙倍高估、近緣報太近。
    static func isSingleCarriageway(
        tags: [String: String]) -> Bool {
        func val(_ k: String) -> String {
            (tags[k] ?? "").trimmingCharacters(in: .whitespaces)
                .lowercased()
        }
        if ["yes", "true", "1", "-1"].contains(val("oneway")) {
            return true
        }
        if ["yes", "true", "1"].contains(val("dual_carriageway"))
            || ["yes", "true", "1"].contains(val("divided")) {
            return true
        }
        return val("junction") == "roundabout"
    }

    /// 等級預設寬（單向車道面版）：trunk/primary/
    /// secondary/tertiary 的雙向預設含兩方向車道，
    /// 單向車道面取半；_link 本就是單一匝道面、
    /// unclassified 以下預設是單一路面實寬（單行
    /// 限制不縮窄路面），不減半以免低估巷道。
    static func defaultWidth(highway: String,
                             singleCarriageway: Bool) -> Double {
        let base = defaultWidth(highway: highway)
        guard singleCarriageway else { return base }
        switch highway {
        case "trunk", "primary", "secondary", "tertiary":
            return base / 2
        default: return base
        }
    }

    /// 長度標籤解析（公尺）：無單位=公尺；支援
    /// m/metre(s)/meter(s)/cm/mm、ft/feet/foot/in/
    /// inch(es)、12'6" 與 12ft6in 複合英制、小數逗號
    /// （5,5）、約值前綴 ~、範圍/多值（5-6、5;6 取
    /// 最大者，寬估計使近緣較早提示）。全字串須吻合，
    /// 尾隨雜字（5abc、5m6）、負值、指數、nan/inf
    /// 一律拒絕往下 fallback，不做部分解析。
    static func parseLengthM(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        var s = raw.trimmingCharacters(in: .whitespaces)
            .lowercased()
        s.removeAll { $0 == " " || $0 == "\t" }
        if s.hasPrefix("~") || s.hasPrefix("≈") { s.removeFirst() }
        guard !s.isEmpty, !s.hasPrefix("-"),
              !s.hasPrefix("+") else { return nil }
        for sep in [";", "–", "—", "-"] where s.contains(sep) {
            let parts = s.split(
                separator: Character(sep),
                omittingEmptySubsequences: false)
            guard parts.count >= 2 else { return nil }
            var vals: [Double] = []
            for part in parts {
                guard let v = parseLengthM(String(part))
                else { return nil }
                vals.append(v)
            }
            return vals.max()
        }
        s = s.replacingOccurrences(of: ",", with: ".")
        func plain(_ t: String) -> Double? {
            guard !t.isEmpty,
                  t.filter({ $0 == "." }).count <= 1,
                  t.allSatisfy({ $0.isNumber || $0 == "." }),
                  t.contains(where: { $0.isNumber })
            else { return nil }
            return Double(t)
        }
        func inchesPart(_ rest0: String) -> Double? {
            var rest = rest0
            for suffix in ["inches", "inch", "in", "\""] {
                if rest.hasSuffix(suffix) {
                    rest = String(rest.dropLast(suffix.count))
                    break
                }
            }
            guard let v = plain(rest), v < 12 else { return nil }
            return v
        }
        if let i = s.firstIndex(of: "'") {
            guard let feet = plain(String(s[..<i]))
            else { return nil }
            let rest = String(s[s.index(after: i)...])
            if rest.isEmpty { return feet * 0.3048 }
            guard let inches = inchesPart(rest) else { return nil }
            return feet * 0.3048 + inches * 0.0254
        }
        if let r = s.range(of: "ft") {
            guard let feet = plain(String(s[..<r.lowerBound]))
            else { return nil }
            let rest = String(s[r.upperBound...])
            if rest.isEmpty { return feet * 0.3048 }
            guard let inches = inchesPart(rest) else { return nil }
            return feet * 0.3048 + inches * 0.0254
        }
        let units: [(String, Double)] = [
            ("millimeters", 0.001), ("millimetres", 0.001),
            ("centimeters", 0.01), ("centimetres", 0.01),
            ("mm", 0.001), ("cm", 0.01),
            ("metres", 1), ("meters", 1),
            ("metre", 1), ("meter", 1),
            ("inches", 0.0254), ("inch", 0.0254),
            ("feet", 0.3048), ("foot", 0.3048),
            ("ft", 0.3048), ("in", 0.0254),
            ("m", 1), ("\"", 0.0254)]
        for (suffix, factor) in units where s.hasSuffix(suffix) {
            guard let v = plain(String(s.dropLast(suffix.count)))
            else { return nil }
            return v * factor
        }
        return plain(s)
    }

    /// 車道數解析：只收整數且 ≤16；2.5/20/abc 視為
    /// 錯誤標籤拒絕，不再乘出寬度後 clamp 25 掩蓋。
    static func parseLaneCount(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s.allSatisfy({ $0.isNumber }),
              let v = Int(s), v <= maxPlausibleLanes
        else { return nil }
        return v
    }

    static func totalLanes(tags: [String: String]) -> Int? {
        if let total = parseLaneCount(tags["lanes"]), total > 0 {
            return total
        }
        let parts = ["lanes:forward", "lanes:backward",
                     "lanes:both_ways"]
            .compactMap { parseLaneCount(tags[$0]) }
        guard !parts.isEmpty else { return nil }
        let sum = parts.reduce(0, +)
        return (sum > 0 && sum <= maxPlausibleLanes) ? sum : nil
    }

    /// 路寬＋來源：width:carriageway/width 實測標示
    /// （合理範圍 1.8–60m，真值不與預設取大，寬路
    /// 不再被 clamp 25 低估）；est_width 是推估，
    /// 除範圍外還須與車道/等級參考寬同量級
    /// （0.25–3.5 倍），離譜值（如住宅巷 est 25m）
    /// 拒絕往下 fallback；次 lanes × 法規車道寬與
    /// （oneway 調整後）等級預設取較大者；都沒有
    /// 才依等級預設。來源全程保留供 log/文案。
    static func widthEstimateWithSource(
        tags: [String: String]) -> WidthEstimate {
        let tags = normalizedTags(tags)
        let highway = enumTokens(tags["highway"]).first
            ?? enumTokens(tags["area:highway"]).first ?? ""
        let fallback = defaultWidth(
            highway: highway,
            singleCarriageway: isSingleCarriageway(tags: tags))
        let byLanes = totalLanes(tags: tags)
            .map { Double($0) * laneWidth(highway: highway) }
        let reference = max(byLanes ?? 0, fallback)
        let measured: [(String, WidthSource)] = [
            ("width:carriageway", .carriageway), ("width", .width)]
        for (key, source) in measured {
            if let w = parseLengthM(tags[key]),
               w >= minPlausibleWidthM, w <= maxPlausibleWidthM {
                return WidthEstimate(widthM: w, source: source)
            }
        }
        if let w = parseLengthM(tags["est_width"]),
           w >= minPlausibleWidthM, w <= maxPlausibleWidthM,
           w >= reference * 0.25, w <= reference * 3.5 {
            return WidthEstimate(widthM: w, source: .estWidth)
        }
        if let byLanes {
            return WidthEstimate(
                widthM: max(byLanes, fallback),
                source: byLanes >= fallback ? .lanes : .default)
        }
        return WidthEstimate(widthM: fallback, source: .default)
    }

    static func widthEstimate(tags: [String: String]) -> Double {
        widthEstimateWithSource(tags: tags).widthM
    }

    /// 查詢結果路寬來源計數（log 用，固定順序）。
    static func widthSourceSummary(ways: [Way]) -> String {
        let order: [WidthSource] = [.carriageway, .width,
                                    .estWidth, .lanes,
                                    .default, .area]
        return order.map { src in
            let n = ways.filter {
                ($0.isArea ? WidthSource.area : $0.widthSource)
                    == src
            }.count
            return "\(src.rawValue)=\(n)"
        }.joined(separator: ",")
    }

    // 機車可走的車行道路；高速公路與行人專用道不顯示。
    static let carHighways: Set<String> = [
        "trunk","trunk_link","primary",
        "primary_link","secondary","secondary_link","tertiary",
        "tertiary_link","unclassified","residential",
        "living_street","service"]

    // --- OSM 過濾矩陣（第19項）---
    // 正規化：key 去空白/小寫/全形冒號/連字號與空白轉底線；
    // 列舉值小寫、空白與連字號轉底線。正規化後重複 key 以
    // ";" 合併，下游一律限制優先，不靠字典順序覆寫。
    private static let accessRanks = [
        "access", "vehicle", "motor_vehicle", "motorcycle"]
    private static let accessAllow: Set<String> = [
        "yes", "permissive", "designated", "official", "public",
        "discouraged", "allowed", "true", "1", "open"]
    private static let groundNo: Set<String> = [
        "no", "false", "0", "none"]
    private static let enumKeys: Set<String> = [
        "highway", "area:highway", "service", "amenity", "bridge",
        "tunnel", "covered", "indoor", "location", "motorroad",
        "expressway", "type", "route", "man_made", "area",
        "disused", "abandoned", "razed", "demolished", "destroyed",
        "removed"]
    private static let filterKeys: Set<String> = [
        "bridge", "tunnel", "covered", "indoor", "location",
        "layer", "level", "motorroad", "expressway", "service",
        "amenity", "man_made", "disused", "abandoned", "razed",
        "demolished", "destroyed", "removed"]

    private static func isAccessKey(_ k: String) -> Bool {
        accessRanks.contains { k == $0 || k.hasPrefix($0 + ":") }
    }
    private static func normKey(_ k: String) -> String {
        var t = k.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "：", with: ":")
        t = t.replacingOccurrences(
            of: "\\s*:\\s*", with: ":", options: .regularExpression)
        t = t.replacingOccurrences(
            of: "[\\s\\-]+", with: "_", options: .regularExpression)
        t = t.replacingOccurrences(
            of: "_+", with: "_", options: .regularExpression)
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "_:"))
    }
    private static func normEnum(_ v: String) -> String {
        var t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        t = t.replacingOccurrences(
            of: "[\\s\\-]+", with: "_", options: .regularExpression)
        t = t.replacingOccurrences(
            of: "_+", with: "_", options: .regularExpression)
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }
    static func normalizedTags(
        _ tags: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in tags {
            let nk = normKey(k)
            guard !nk.isEmpty else { continue }
            let nv: String
            if enumKeys.contains(nk) || isAccessKey(nk) {
                // conditional 值含 @ 與括號條件，只小寫去頭尾
                // 空白，token 正規化在解析條件時做。
                nv = nk.hasSuffix(":conditional")
                    ? v.trimmingCharacters(
                        in: .whitespacesAndNewlines).lowercased()
                    : normEnum(v)
            } else {
                nv = v.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            }
            guard !nv.isEmpty else { continue }
            out[nk] = out[nk].map { $0 + ";" + nv } ?? nv
        }
        return out
    }
    static func enumTokens(_ v: String?) -> [String] {
        (v ?? "").split(separator: ";")
            .map { normEnum(String($0)) }.filter { !$0.isEmpty }
    }
    /// nil=未標；true=一般可走；false=受限/未知（fail-closed）。
    /// 受限含 no/private/destination/delivery/customers/permit/
    /// agricultural/forestry/emergency/dismount/use_sidepath/
    /// unknown 與一切不在 allow 清單的值；多 token 任一受限
    /// 即受限。
    private static func accessValueAllows(_ v: String?) -> Bool? {
        let toks = enumTokens(v)
        guard !toks.isEmpty else { return nil }
        return toks.allSatisfy { accessAllow.contains($0) }
    }
    /// 條件值切分：括號內 ";" 是時段分隔，不切。
    private static func conditionalEntries(_ v: String) -> [String] {
        var parts: [String] = []
        var depth = 0
        var cur = ""
        for ch in v {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if ch == ";" && depth == 0 {
                parts.append(cur); cur = ""
            } else {
                cur.append(ch)
            }
        }
        parts.append(cur)
        return parts.compactMap { part in
            let head = part.split(separator: "@").first
                .map(String.init) ?? ""
            let tok = normEnum(head)
            return tok.isEmpty ? nil : tok
        }
    }
    /// access 階層：access<vehicle<motor_vehicle<motorcycle，
    /// 最特定者決定有效機車權限；方向標籤逐向判定（同階層
    /// 方向標籤較特定），任一向一般可走即收。條件標籤不
    /// 評估時間：同等以上特定度的限制型條件即排除（無法
    /// 證明現在可走），許可型條件不救援無條件限制（條件外
    /// 回到基礎限制）。舊式 date_on/hour_on 等視為 access
    /// 階層限制型條件。階層外標籤（如公車專用組合）不參與
    /// 判定、不開例外。
    private static func motorcycleGeneral(
        tags: [String: String]) -> Bool {
        var allowedRanks: [Double] = []
        for direction in ["forward", "backward"] {
            var bestRank = -1.0
            var best: Bool? = nil
            for (rank, key) in accessRanks.enumerated() {
                for (suffix, bonus) in [("", 0.0),
                                        (":" + direction, 0.5)] {
                    if let val = accessValueAllows(
                        tags[key + suffix]),
                       Double(rank) + bonus > bestRank {
                        bestRank = Double(rank) + bonus
                        best = val
                    }
                }
            }
            if best ?? true { allowedRanks.append(bestRank) }
        }
        guard let minAllowed = allowedRanks.min() else {
            return false
        }
        var condRank = -1.0
        var condRestrictive = false
        for (rank, key) in accessRanks.enumerated() {
            for suffix in [":conditional", ":forward:conditional",
                           ":backward:conditional"] {
                guard let raw = tags[key + suffix] else { continue }
                let entries = conditionalEntries(raw)
                let restrictive = entries.isEmpty || entries.contains {
                    !accessAllow.contains($0)
                }
                if Double(rank) > condRank {
                    condRank = Double(rank)
                    condRestrictive = restrictive
                } else if Double(rank) == condRank {
                    condRestrictive = condRestrictive || restrictive
                }
            }
        }
        if condRank < 0,
           ["date_on", "date_off", "day_on", "day_off",
            "hour_on", "hour_off"].contains(where: { tags[$0] != nil }) {
            condRank = 0
            condRestrictive = true
        }
        return !(condRestrictive && condRank > minAllowed)
    }
    /// 橋/隧/covered/indoor 非 no 值（含 viaduct/
    /// building_passage/arcade/room 等變體）即非地面；
    /// location 只收地面值；layer/level 每個 token 須可
    /// 解析且為 0（"0;1"、"+1"、不可解析值都排除）。
    private static func groundLevel(tags: [String: String]) -> Bool {
        for key in ["bridge", "tunnel", "covered", "indoor",
                    "motorroad", "expressway"] {
            if enumTokens(tags[key]).contains(
                where: { !groundNo.contains($0) }) { return false }
        }
        if enumTokens(tags["location"]).contains(where: {
            !["surface", "on_ground", "ground", "outdoor",
              "outside"].contains($0)
        }) { return false }
        if enumTokens(tags["man_made"]).contains(
            where: { $0 == "bridge" || $0 == "tunnel" }) {
            return false
        }
        for key in ["layer", "level"] {
            guard let raw = tags[key] else { continue }
            for tok in raw.split(whereSeparator: {
                $0 == ";" || $0 == ","
            }) {
                let t = String(tok).trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { continue }
                guard let num = Double(t), num.isFinite, num == 0
                else { return false }
            }
        }
        return true
    }
    /// relation 限制標籤併入成員 way：只併過濾相關 key，
    /// 衝突以 ";" 合併讓限制優先（route relation 標限制
    /// 不得被成員 way 的許可繞過，反之亦然）；relation 的
    /// 名稱/編號/分類不併入，不覆寫成員分類。
    static func mergeFilterTags(
        base: [String: String],
        extra: [String: String]) -> [String: String] {
        var out = normalizedTags(base)
        for (k, v) in normalizedTags(extra)
        where filterKeys.contains(k) || isAccessKey(k) {
            if let old = out[k], old != v {
                out[k] = old + ";" + v
            } else {
                out[k] = v
            }
        }
        return out
    }
    /// relation 本體成路只限 multipolygon 路面；route 等
    /// 其他 relation 不當路面（成員 way 各自判定＋限制標籤
    /// 併入），轉彎限制 relation 不刪路。
    static func relationIsRoad(tags: [String: String]) -> Bool {
        enumTokens(normalizedTags(tags)["type"]) == ["multipolygon"]
    }

    static func accept(tags: [String: String]) -> Bool {
        let tags = normalizedTags(tags)
        // highway / area:highway 雙標籤任一非車路即拒；
        // 多 token 須全為車路。
        var seen = false
        for key in ["highway", "area:highway"] {
            let toks = enumTokens(tags[key])
            if !toks.isEmpty {
                seen = true
                if toks.contains(where: {
                    !carHighways.contains($0)
                }) { return false }
            }
        }
        guard seen else { return false }
        if tags["area:highway"] != nil,
           enumTokens(tags["area"]).contains(
               where: { groundNo.contains($0) }) { return false }
        // 生命週期：已停用/拆除的路不顯示。
        for key in ["disused", "abandoned", "razed", "demolished",
                    "destroyed", "removed"] {
            if enumTokens(tags[key]).contains(
                where: { !groundNo.contains($0) }) { return false }
        }
        for k in tags.keys where k.contains(":") {
            let head = k.split(separator: ":").first.map(String.init) ?? ""
            let rest = String(k.dropFirst(head.count + 1))
            if ["disused", "abandoned", "razed", "demolished"]
                .contains(head),
               rest == "highway" || rest == "area:highway" {
                return false
            }
        }
        // service 只收一般巷道/社區道路，停車場內部不顯示。
        if enumTokens(tags["service"]).contains(where: {
            ["parking_aisle", "driveway", "emergency_access",
             "drive_through", "parking", "parking_space"]
                .contains($0)
        }) { return false }
        if enumTokens(tags["amenity"]).contains(where: {
            ["parking", "parking_space", "parking_entrance"]
                .contains($0)
        }) { return false }
        guard groundLevel(tags: tags) else { return false }
        return motorcycleGeneral(tags: tags)
    }

    /// ENU（相對使用者）→ lat/fwd，headingDeg 北=0 順時針。
    static func toUser(e: Double, n: Double,
                       headingDeg: Double) -> Pt {
        let h = headingDeg * .pi / 180
        // 前向單位向量 (sin h, cos h)；右向 (cos h, -sin h)
        return Pt(lat: e * cos(h) - n * sin(h),
                  fwd: e * sin(h) + n * cos(h))
    }

    /// Sutherland–Hodgman 單邊裁剪：保留 axis 座標
    /// （lat 或 fwd）≤ bound（keepLE）或 ≥ bound 的半平面，
    /// 跨界邊以線性內插求交點——形狀是原多邊形與半平面
    /// 的真交集，不是逐點 clamp 拉角。
    private static func clipAxis(_ poly: [Pt], fwdAxis: Bool,
                                 keepLE: Bool, bound: Double) -> [Pt] {
        guard !poly.isEmpty else { return [] }
        func coord(_ p: Pt) -> Double { fwdAxis ? p.fwd : p.lat }
        var out: [Pt] = []
        for i in poly.indices {
            let cur = poly[i], prev = poly[(i + poly.count - 1) % poly.count]
            let curIn = keepLE ? coord(cur) <= bound : coord(cur) >= bound
            let prevIn = keepLE ? coord(prev) <= bound : coord(prev) >= bound
            if curIn != prevIn {
                let t = (bound - coord(prev)) / (coord(cur) - coord(prev))
                out.append(Pt(
                    lat: prev.lat + t * (cur.lat - prev.lat),
                    fwd: prev.fwd + t * (cur.fwd - prev.fwd)))
            }
            if curIn { out.append(cur) }
        }
        return out
    }

    /// Sutherland–Hodgman：多邊形裁剪到 lat ∈ [lo, hi]。
    static func clipLat(_ poly: [Pt], lo: Double, hi: Double) -> [Pt] {
        clipAxis(clipAxis(poly, fwdAxis: false, keepLE: false, bound: lo),
                 fwdAxis: false, keepLE: true, bound: hi)
    }

    /// 顯示多邊形真裁剪：Sutherland–Hodgman 依序裁到
    /// lat ∈ ±displayLatM、fwd ∈ [displayFwdMinM, displayRoadM]。
    /// 逐點 clamp 會把界外遠角拉回界邊、長斜段畫成貼腳邊
    /// 大三角形（或退化成線）；裁剪只保留範圍內的真交集，
    /// 界邊交點 fwd/lat 由原邊內插。頂點恰在界上時交點與
    /// 頂點重複，去重避免佔 JS 契約每段 ≤8 點額度；
    /// 結果 <3 點 = 與顯示範圍無面積交集，呼叫端不畫該段
    /// （nearest 不受影響，仍由中心線交集決定）。
    static func clipDisplay(_ poly: [Pt]) -> [Pt] {
        var pts = clipLat(poly, lo: -Parameters.displayLatM,
                          hi: Parameters.displayLatM)
        pts = clipAxis(pts, fwdAxis: true, keepLE: false,
                       bound: Parameters.displayFwdMinM)
        pts = clipAxis(pts, fwdAxis: true, keepLE: true,
                       bound: Parameters.displayRoadM)
        var out: [Pt] = []
        for p in pts {
            if let last = out.last,
               abs(p.lat - last.lat) <= 1e-9,
               abs(p.fwd - last.fwd) <= 1e-9 { continue }
            out.append(p)
        }
        if out.count > 1, let first = out.first, let last = out.last,
           abs(first.lat - last.lat) <= 1e-9,
           abs(first.fwd - last.fwd) <= 1e-9 {
            out.removeLast()
        }
        return out
    }

    /// 顯示段封頂：先全掃收集全部候選，依最近邊距離排序
    /// 取最近 maxSegments 段。不可掃描途中按 Overpass 順序
    /// 先到先截，否則最近的路面可能被擠掉不畫。同距保持
    /// 原掃描順序（sorted 穩定排序）。
    static func nearestSegments(_ segs: [Segment]) -> [Segment] {
        Array(segs.sorted { $0.nearestM < $1.nearestM }
            .prefix(Parameters.maxSegments))
    }

    /// 走廊中心線（lat=0）與多邊形交集區間（fwd 範圍）。
    /// 邊跨 lat=0 處線性內插交點，排序後兩兩配對
    /// （even-odd，非凸 area 多邊形可有多段）。只擦邊界
    /// （頂點/邊恰在中心線）交點重合或不成對，區間長
    /// 度≈0，後續擦邊門檻擋下。
    static func centerlineIntervals(_ poly: [Pt])
        -> [(lo: Double, hi: Double)] {
        guard poly.count >= 3 else { return [] }
        var crossings: [Double] = []
        for i in poly.indices {
            let prev = poly[(i + poly.count - 1) % poly.count]
            let cur = poly[i]
            if (prev.lat < 0) != (cur.lat < 0) {
                let t = (0 - prev.lat) / (cur.lat - prev.lat)
                crossings.append(
                    prev.fwd + t * (cur.fwd - prev.fwd))
            }
        }
        crossings.sort()
        var out: [(lo: Double, hi: Double)] = []
        var j = 0
        while j + 1 < crossings.count {
            out.append((lo: crossings[j], hi: crossings[j + 1]))
            j += 2
        }
        return out
    }

    /// 中心線交集合格區間（最近邊判定）：同一條 way 的
    /// 相鄰路段四邊形交集先合併（節點恰落在中心線附近
    /// 時不被切碎誤判擦邊），再套門檻——區間長
    /// ≥centerlineMinOverlapM（只擦角落不觸發）、多邊形
    /// 須嚴格跨中心線兩側（邊恰壓中心線的擦邊不觸發，
    /// 左右對稱）、區間須伸到前方（hi≥0）且近端
    /// ≤maxM。回傳每段合格區間的最近邊（中心線入路
    /// 距離，入路點在身後 clamp 0）與貢獻多邊形索引。
    static func centerlineQualifying(
        polys: [[Pt]], maxM: Double)
        -> [(near: Double, lo: Double, hi: Double,
             polyIdx: [Int])] {
        struct Hit { var lo: Double; var hi: Double; var idx: Int }
        var hits: [Hit] = []
        for (idx, poly) in polys.enumerated() {
            for iv in centerlineIntervals(poly) {
                hits.append(Hit(lo: iv.lo, hi: iv.hi, idx: idx))
            }
        }
        hits.sort { $0.lo < $1.lo }
        var merged: [(lo: Double, hi: Double, idx: [Int])] = []
        for hit in hits {
            if var last = merged.last,
               hit.lo <= last.hi + 1e-9 {
                last.hi = max(last.hi, hit.hi)
                if !last.idx.contains(hit.idx) {
                    last.idx.append(hit.idx)
                }
                merged[merged.count - 1] = last
            } else {
                merged.append((hit.lo, hit.hi, [hit.idx]))
            }
        }
        var out: [(near: Double, lo: Double, hi: Double,
                   polyIdx: [Int])] = []
        for m in merged {
            guard m.hi >= 0,
                  m.hi - m.lo
                      >= Parameters.centerlineMinOverlapM,
                  m.lo <= maxM else { continue }
            // 節點恰在中心線時相鄰段邊壓中心線、本身無
            // 交集，但它是同一路面跨到另一側的證據，也
            // 要畫：邊在區間 fwd 範圍內觸及 lat=0 者併入。
            var idx = m.idx
            for (i, poly) in polys.enumerated()
            where !idx.contains(i) {
                var touches = false
                for j in poly.indices {
                    let a = poly[j]
                    let b = poly[(j + 1) % poly.count]
                    if a.lat == 0, b.lat == 0 {
                        if min(a.fwd, b.fwd) <= m.hi,
                           max(a.fwd, b.fwd) >= m.lo {
                            touches = true
                        }
                    } else if (a.lat <= 0) != (b.lat <= 0)
                        || (a.lat >= 0) != (b.lat >= 0) {
                        let t = (0 - a.lat) / (b.lat - a.lat)
                        let f = a.fwd + t * (b.fwd - a.fwd)
                        if f >= m.lo - 1e-9,
                           f <= m.hi + 1e-9 { touches = true }
                    }
                }
                if touches { idx.append(i) }
            }
            let lats = idx.flatMap { polys[$0].map(\.lat) }
            guard let latLo = lats.min(),
                  let latHi = lats.max(),
                  latLo < 0, latHi > 0 else { continue }
            out.append((near: max(0, m.lo), lo: m.lo, hi: m.hi,
                        polyIdx: idx))
        }
        return out
    }

    /// 原點（使用者）是否在路面多邊形內部。邊界上不算
    /// 在內：路緣恰在腳邊與已在車道內是不同狀態，
    /// 前者 nearest=0 但 onRoad=false。
    static func containsOrigin(_ poly: [Pt]) -> Bool {
        guard poly.count >= 3 else { return false }
        var inside = false
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            // 邊界檢查：原點到邊距離 ~0 視為在邊緣上
            let dx = b.lat - a.lat, dy = b.fwd - a.fwd
            let len2 = dx * dx + dy * dy
            if len2 > 0 {
                let t = min(max(-(a.lat * dx + a.fwd * dy) / len2,
                                0), 1)
                if hypot(a.lat + t * dx, a.fwd + t * dy) < 1e-9 {
                    return false
                }
            }
            if (a.fwd > 0) != (b.fwd > 0),
               0 < (b.lat - a.lat) * (0 - a.fwd) / (b.fwd - a.fwd)
                   + a.lat {
                inside.toggle()
            }
        }
        return inside
    }

    // MARK: area 多邊形（第20項：抽稀保最近邊/平行過濾/
    // 退化隔離）。area 無中心線方向，舊法均勻 stride 抽稀
    // 會切掉最近邊的凸出部、凹多邊形在 JS fan 三角化溢出
    // 凹口、退化環（自交/共線/NaN）混入 nearest/onRoad，
    // 且一段畸形就被 JS 驗證殺掉整層道路顯示。

    private static func cross(_ a: Pt, _ b: Pt, _ c: Pt) -> Double {
        (b.lat - a.lat) * (c.fwd - a.fwd)
            - (b.fwd - a.fwd) * (c.lat - a.lat)
    }

    private static func signedArea2(_ poly: [Pt]) -> Double {
        var sum = 0.0
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            sum += a.lat * b.fwd - b.lat * a.fwd
        }
        return sum
    }

    private static func pointOnSegment(_ p: Pt, _ a: Pt,
                                       _ b: Pt) -> Bool {
        abs(cross(a, b, p)) <= 1e-9
            && p.lat >= min(a.lat, b.lat) - 1e-9
            && p.lat <= max(a.lat, b.lat) + 1e-9
            && p.fwd >= min(a.fwd, b.fwd) - 1e-9
            && p.fwd <= max(a.fwd, b.fwd) + 1e-9
    }

    private static func segmentsIntersect(_ a: Pt, _ b: Pt,
                                          _ c: Pt, _ d: Pt) -> Bool {
        let d1 = cross(c, d, a), d2 = cross(c, d, b)
        let d3 = cross(a, b, c), d4 = cross(a, b, d)
        if ((d1 > 1e-12 && d2 < -1e-12)
            || (d1 < -1e-12 && d2 > 1e-12))
            && ((d3 > 1e-12 && d4 < -1e-12)
                || (d3 < -1e-12 && d4 > 1e-12)) {
            return true
        }
        return (abs(d1) <= 1e-12 && pointOnSegment(a, c, d))
            || (abs(d2) <= 1e-12 && pointOnSegment(b, c, d))
            || (abs(d3) <= 1e-12 && pointOnSegment(c, a, b))
            || (abs(d4) <= 1e-12 && pointOnSegment(d, a, b))
    }

    /// area 環清理/退化隔離：非有限座標、去重後 <3 點、
    /// 零面積（共線）、自交（bowtie/自觸）或回折尖刺一律
    /// 回 []，呼叫端只跳過該 way——不計 nearest/onRoad，
    /// 不讓退化段進顯示段殺掉整層，其他 way 照常評估。
    /// 自交檢查 O(n²) 只做 n≤160（parse 已封頂 256 點）；
    /// 更大的環靠顯示裁剪＋抽稀弦檢查＋JS 耳切停損。
    static func cleanAreaPolygon(_ poly: [Pt]) -> [Pt] {
        var out: [Pt] = []
        for p in poly {
            guard p.lat.isFinite, p.fwd.isFinite else { return [] }
            if let last = out.last,
               hypot(p.lat - last.lat, p.fwd - last.fwd) <= 1e-6 {
                continue
            }
            out.append(p)
        }
        while out.count > 1, let first = out.first,
              let last = out.last,
              hypot(first.lat - last.lat,
                    first.fwd - last.fwd) <= 1e-6 {
            out.removeLast()
        }
        guard out.count >= 3,
              abs(signedArea2(out)) > 2e-6 else { return [] }
        let n = out.count
        if n <= 160 {
            for i in 0..<n {
                let a = out[i], b = out[(i + 1) % n]
                let c = out[(i + 2) % n]
                // 回折尖刺：b 處兩邊共線同向（原路折返）
                let v1 = Pt(lat: a.lat - b.lat, fwd: a.fwd - b.fwd)
                let v2 = Pt(lat: c.lat - b.lat, fwd: c.fwd - b.fwd)
                if abs(v1.lat * v2.fwd - v1.fwd * v2.lat) <= 1e-12,
                   v1.lat * v2.lat + v1.fwd * v2.fwd > 0 {
                    return []
                }
                for j in (i + 1)..<n {
                    if j == i + 1 || (i == 0 && j == n - 1) {
                        continue
                    }
                    let d = out[j], e = out[(j + 1) % n]
                    // 包圍盒不交先跳過，常見長環多數邊對在此排除
                    if max(min(a.lat, b.lat), min(d.lat, e.lat))
                        > min(max(a.lat, b.lat),
                              max(d.lat, e.lat)) + 1e-12 { continue }
                    if max(min(a.fwd, b.fwd), min(d.fwd, e.fwd))
                        > min(max(a.fwd, b.fwd),
                              max(d.fwd, e.fwd)) + 1e-12 { continue }
                    if segmentsIntersect(a, b, d, e) { return [] }
                }
            }
        }
        return out
    }

    /// area 平行/斜交過濾：以面積二階矩主軸判路面走向。
    /// 平行側路/身後路面已由中心線交集（嚴格跨 lat=0、
    /// 區間伸到前方）擋下；淺角（<35°）細長路面放行是
    /// 第7項定案（前方同向車道/Y 型匯入/淺角穿越），不
    /// 一律抑制。斜交（35–55°）細長路面套中心線同一
    /// 入廊門檻：與走廊重疊 ≥0.9m 才提示，只擦邊不報。
    /// 非細長（路口/方形路面）主軸不可信，放行靠交集判定。
    /// 已在路面內（inside）永遠放行（onRoad 對照）。
    static func areaAngleAllows(_ poly: [Pt],
                                inside: Bool) -> Bool {
        if inside { return true }
        let area = signedArea2(poly) / 2
        guard abs(area) > 1e-12 else { return false }
        var cx = 0.0, cy = 0.0
        var cxx = 0.0, cyy = 0.0, cxy = 0.0
        for i in poly.indices {
            let p = poly[i], q = poly[(i + 1) % poly.count]
            let cr = p.lat * q.fwd - q.lat * p.fwd
            cx += (p.lat + q.lat) * cr
            cy += (p.fwd + q.fwd) * cr
            cxx += cr * (p.lat * p.lat + p.lat * q.lat
                         + q.lat * q.lat)
            cyy += cr * (p.fwd * p.fwd + p.fwd * q.fwd
                         + q.fwd * q.fwd)
            cxy += cr * (2 * p.lat * p.fwd + p.lat * q.fwd
                         + q.lat * p.fwd + 2 * q.lat * q.fwd)
        }
        cx /= 6 * area; cy /= 6 * area
        cxx = cxx / (12 * area) - cx * cx
        cyy = cyy / (12 * area) - cy * cy
        cxy = cxy / (24 * area) - cx * cy
        let disc = sqrt(max(0, (cxx - cyy) * (cxx - cyy) / 4
                            + cxy * cxy))
        let lambdaMax = (cxx + cyy) / 2 + disc
        let lambdaMin = max(0, (cxx + cyy) / 2 - disc)
        guard lambdaMax > 1e-12 else { return false }
        let aspect = lambdaMin <= 1e-12
            ? Double.infinity : sqrt(lambdaMax / lambdaMin)
        if aspect < 1.8 { return true }
        let v1 = Pt(lat: lambdaMax - cyy, fwd: cxy)
        let v2 = Pt(lat: cxy, fwd: lambdaMax - cxx)
        var axis = (v1.lat * v1.lat + v1.fwd * v1.fwd
                    >= v2.lat * v2.lat + v2.fwd * v2.fwd) ? v1 : v2
        if axis.lat == 0, axis.fwd == 0 {
            axis = cxx >= cyy ? Pt(lat: 1, fwd: 0)
                              : Pt(lat: 0, fwd: 1)
        }
        let angle = atan2(abs(axis.lat), abs(axis.fwd)) * 180 / .pi
        if angle < Parameters.shallowMaxDeg
            || angle >= Parameters.crossEnterDeg { return true }
        let lats = poly.map(\.lat)
        guard let latLo = lats.min(), let latHi = lats.max()
        else { return false }
        let overlap = min(latHi, Parameters.corridorHalfM)
            - max(latLo, -Parameters.corridorHalfM)
        return overlap >= Parameters.diagonalEnterOverlapM - 1e-9
    }

    /// area 顯示抽稀（≤8 點 JS 契約）保最近邊：先保護
    /// 入路邊（中心線交集入點所在邊）兩端點——均勻 stride
    /// 會把凸出的最近邊整段切掉、顯示近緣比 nearest 遠；
    /// 已在路面內保護離原點最近兩點且抽稀不得把原點切
    /// 出多邊形。再以 Visvalingam 最小耳面積逐點移除，
    /// 弦不得與非相鄰邊相交（不造自交環）、移除後中心線
    /// 入點不得漂移 >0.01m。減不到 8 點或結果退化回 []
    /// 只不畫該段，nearest 已計、其他段不受影響。
    static func simplifyAreaDisplay(_ ring: [Pt], near: Double,
                                    inside: Bool) -> [Pt] {
        guard ring.count >= 3 else { return [] }
        var pts = ring
        var protected = [Bool](repeating: false, count: pts.count)
        if inside {
            let order = pts.indices.sorted {
                hypot(pts[$0].lat, pts[$0].fwd)
                    < hypot(pts[$1].lat, pts[$1].fwd)
            }
            for i in order.prefix(2) { protected[i] = true }
        } else if Parameters.displayRoadM >= near {
            for i in pts.indices {
                let a = pts[i], b = pts[(i + 1) % pts.count]
                if (a.lat < 0) != (b.lat < 0) {
                    let t = (0 - a.lat) / (b.lat - a.lat)
                    let f = a.fwd + t * (b.fwd - a.fwd)
                    if abs(f - near) <= 1e-6 {
                        protected[i] = true
                        protected[(i + 1) % pts.count] = true
                        break
                    }
                } else if a.lat == 0, abs(a.fwd - near) <= 1e-6 {
                    protected[(i + pts.count - 1) % pts.count] = true
                    protected[i] = true
                    protected[(i + 1) % pts.count] = true
                    break
                }
            }
        }
        // 共線中間點先移除（密集描邊不佔 8 點額度）
        var changed = true
        while changed, pts.count > 3 {
            changed = false
            for i in pts.indices where !protected[i] {
                if pointOnSegment(
                    pts[i], pts[(i + pts.count - 1) % pts.count],
                    pts[(i + 1) % pts.count]) {
                    pts.remove(at: i)
                    protected.remove(at: i)
                    changed = true
                    break
                }
            }
        }
        func entryOK(_ trial: [Pt]) -> Bool {
            if inside { return containsOrigin(trial) }
            if near > Parameters.displayRoadM { return true }
            return centerlineIntervals(trial).contains {
                abs($0.lo - near) <= 0.01 && $0.hi > $0.lo
            }
        }
        while pts.count > 8 {
            let candidates = pts.indices.sorted {
                abs(cross(pts[($0 + pts.count - 1) % pts.count],
                          pts[$0],
                          pts[($0 + 1) % pts.count]))
                    < abs(cross(pts[($1 + pts.count - 1) % pts.count],
                                pts[$1],
                                pts[($1 + 1) % pts.count]))
            }
            var removed = false
            for i in candidates where !protected[i] {
                let n = pts.count
                let a = pts[(i + n - 1) % n], b = pts[(i + 1) % n]
                var bad = false
                for j in 0..<n {
                    // 跳過與弦共端點的相鄰邊與被取代的兩邊
                    if j == i || j == (i + n - 1) % n
                        || j == (i + 1) % n
                        || j == (i + n - 2) % n { continue }
                    if segmentsIntersect(a, b, pts[j],
                                         pts[(j + 1) % n]) {
                        bad = true
                        break
                    }
                }
                if bad { continue }
                var trial = pts
                trial.remove(at: i)
                if !entryOK(trial) { continue }
                pts = trial
                protected.remove(at: i)
                removed = true
                break
            }
            if !removed { break }
        }
        guard pts.count >= 3, pts.count <= 8,
              abs(signedArea2(pts)) > 2e-9,
              pts.allSatisfy({
                  $0.lat.isFinite && $0.fwd.isFinite
                      && abs($0.lat) <= Parameters.displayLatM + 1e-9
                      && $0.fwd >= Parameters.displayFwdMinM - 1e-9
                      && $0.fwd <= Parameters.displayRoadM + 1e-9
              }) else { return [] }
        return pts
    }

    /// 依朝向即時重算：轉身只重投影快取幾何，不重查網路。
    /// nearest/segments 不在顯示上限 displayRoadM(10m) 截斷，
    /// 回報到遲滯退出門檻 roadExitM(10.5m)，否則 10–10.5m
    /// 遲滯帶永遠看不到、邊界一跨 10m 就縮放閃爍；多邊形
    /// fwd 仍 clamp 到 10m（雷達範圍與 JS 契約上限），
    /// 那只是顯示裁剪，不影響 nearest 真值。
    /// angleState 跨輪保留角度遲滯（呼叫端持有、stop 時清）；
    /// 中心線掃描結束時修剪本輪未見路段，狀態量≤路段數。
    static func evaluate(ways: [Way], userE: Double, userN: Double,
                         headingDeg: Double,
                         angleState: inout [SegmentKey: AngleMode])
        -> (segments: [Segment], nearest: Double?,
            onRoad: Bool) {
        var out: [Segment] = []
        var nearest: Double? = nil
        var onRoad = false
        var seenSegments: Set<SegmentKey> = []
        // 防禦上限（第18項）：parse 已封頂，這裡再擋
        // 直接呼叫端傳入無界 ways/點數——MainActor 上
        // 每 heading 回呼都跑 evaluate，掃描量必須有界。
        // 候選段收集途中定期只留最近 maxSegments 段
        // （被丟者已有 24 段不比它遠，不影響最終最近段），
        // 候選陣列/排序不隨路段數無界成長。
        let boundedWays = Array(
            ways.prefix(Parameters.maxWays))
        var edgeBudget = Parameters.maxTotalPoints
        func appendCandidate(_ seg: Segment) {
            out.append(seg)
            if out.count >= Parameters.maxCandidateSegments {
                out = nearestSegments(out)
            }
        }
        // area:highway 路面多邊形（真寬度/最近邊）與中心線
        // 都評估，nearest 取兩者最近邊最小者。area 命中不得
        // 全域抑制中心線：遠處 area 會藏掉近處巷道。
        for way in boundedWays where way.isArea {
            guard edgeBudget > 0 else { break }
            edgeBudget -= min(way.enu.count,
                              Parameters.maxPointsPerWay)
            let rawPoly = way.enu
                .prefix(Parameters.maxPointsPerWay).map {
                toUser(e: $0.e - userE, n: $0.n - userN,
                       headingDeg: headingDeg)
            }
            // 退化隔離（第20項）：自交/共線/NaN 環只跳過
            // 該 way，不計 nearest/onRoad、不進顯示段。
            let poly = Self.cleanAreaPolygon(rawPoly)
            guard !poly.isEmpty else { continue }
            let inside = Self.containsOrigin(poly)
            if inside { onRoad = true }
            // 最近邊：走廊中心線（lat=0）與路面多邊形交集
            // 的入路距離（回報至退出門檻供遲滯，進入仍須
            // ≤9.5m）。舊法裁到走廊 ±0.9m 取 min fwd，斜交
            // 時取到走廊側緣而低報，只擦走廊側邊、中心線
            // 沒進路也觸發；交集長度門檻擋擦角。平行側路
            // 不嚴格跨中心線、身後路面交集 hi≤0（恰止於
            // 腳邊的後方路面亦然）都不觸發；前方路緣恰在
            // 腳邊（lo=0、hi>0）保留 near=0。已在路面內
            // 者即使交集短也 near=0 照畫（onRoad 對照）。
            // 斜交細長路面再套主軸入廊過濾（areaAngleAllows）。
            var near = Self.centerlineQualifying(
                polys: [poly], maxM: Parameters.roadExitM)
                .filter { $0.hi > 1e-9 }
                .map(\.near).min()
            if near == nil, inside { near = 0 }
            guard let near,
                  Self.areaAngleAllows(poly, inside: inside)
            else { continue }
            nearest = min(nearest ?? .infinity, near)
            // 先真裁剪到顯示範圍再抽稀保最近邊：舊法先抽稀
            // 再逐點 clamp，界外頂點被拉回界邊扭曲形狀；
            // 均勻 stride 又會切掉凸出的最近邊。抽稀保護
            // 入路邊端點、弦不自交、入點不漂移（見
            // simplifyAreaDisplay）。JS 契約每段 ≤8 點：
            // 減不到或退化只不畫該段（nearest 已計），不讓
            // 一段畸形殺掉整層。段數封頂延到全掃完依距離
            // 排序（nearestSegments）。
            let clipped = Self.clipDisplay(poly)
            let sampled = Self.simplifyAreaDisplay(
                clipped, near: near, inside: inside)
            if sampled.count >= 3 {
                appendCandidate(
                    Segment(polygon: sampled, nearestM: near,
                            widthSource: .area))
            }
        }
        for way in boundedWays where !way.isArea {
            guard edgeBudget > 0 else { break }
            let pointCount = min(way.enu.count,
                                 Parameters.maxPointsPerWay)
            guard pointCount >= 2 else { continue }
            let edgeCount = min(pointCount - 1, edgeBudget)
            edgeBudget -= edgeCount
            // 本 way 候選段先收集，掃完再算中心線交集：
            // 相鄰路段交集須合併，節點切段不誤判擦邊。
            var candidatePolys: [[Pt]] = []
            var insideIdx: Set<Int> = []
            for i in 0..<edgeCount {
                let a = toUser(e: way.enu[i].e - userE,
                               n: way.enu[i].n - userN,
                               headingDeg: headingDeg)
                let b = toUser(e: way.enu[i + 1].e - userE,
                               n: way.enu[i + 1].n - userN,
                               headingDeg: headingDeg)
                let dx = b.lat - a.lat, dy = b.fwd - a.fwd
                let len = hypot(dx, dy)
                guard len > 0.01 else { continue }
                // 夾角：切線 vs 前向，0=平行、90=橫切
                let angle = atan2(abs(dx), abs(dy)) * 180 / .pi
                let half = way.widthM / 2
                let nx = -dy / len * half, ny = dx / len * half
                let poly = [Pt(lat: a.lat + nx, fwd: a.fwd + ny),
                            Pt(lat: b.lat + nx, fwd: b.fwd + ny),
                            Pt(lat: b.lat - nx, fwd: b.fwd - ny),
                            Pt(lat: a.lat - nx, fwd: a.fwd - ny)]
                // 平行/淺角（<35°）不再一律抑制：已在車道、
                // 前方同向車道、Y 型匯入、淺角穿越都靠走廊
                // 重疊判定——路面多邊形切入前方走廊 ±0.9m
                // 才入候選，走廊外的平行側路重疊<0 不入選；
                // 最近邊/觸發再由中心線交集判定（見下）。
                // 35–55° 斜交放寬入廊：不須完整橫跨走廊，
                // 與走廊重疊≥0.9m（至少觸及中線）即入候選，
                // 只擦邊（重疊<0.9）仍不觸發，避免側邊斜路
                // 誤報。35°/55° 邊界帶遲滯（nextAngleMode），
                // 朝向抖動不閃爍。
                // 已在車道判定獨立於角度/走廊過濾：原點在
                // 路面多邊形內即 onRoad（平行沿路走亦然）。
                let inside = Self.containsOrigin(poly)
                if inside { onRoad = true }
                let lats = poly.map(\.lat)
                guard let latLo = lats.min(), let latHi = lats.max()
                else { continue }
                let overlap = min(latHi, Parameters.corridorHalfM)
                    - max(latLo, -Parameters.corridorHalfM)
                let key = SegmentKey(
                    id: way.id, index: i,
                    ax: Int((way.enu[i].e * 10).rounded()),
                    ay: Int((way.enu[i].n * 10).rounded()),
                    bx: Int((way.enu[i + 1].e * 10).rounded()),
                    by: Int((way.enu[i + 1].n * 10).rounded()))
                seenSegments.insert(key)
                let mode = Self.nextAngleMode(
                    prev: angleState[key], angleDeg: angle,
                    overlapM: overlap)
                angleState[key] = mode
                if mode == nil {
                    // 未入廊不提示接近，但人已在路面內時
                    // 仍畫該段，不讓 onRoad 無圖對照。
                    if inside {
                        let clipped = Self.clipDisplay(poly)
                        if clipped.count >= 3 {
                            appendCandidate(Segment(
                                polygon: clipped, nearestM: 0,
                                widthSource: way.widthSource,
                                widthM: way.widthM))
                        }
                    }
                    continue
                }
                if inside {
                    insideIdx.insert(candidatePolys.count)
                }
                candidatePolys.append(poly)
            }
            // 最近邊：走廊中心線（lat=0）與路面多邊形交集
            // 的入路距離（回報至退出門檻供遲滯，進入仍須
            // ≤9.5m）。舊法裁到走廊 ±0.9m 取 min fwd，斜交
            // 時取到走廊側緣而低報（人沿中心線還沒走到
            // 那點），只擦走廊側邊、中心線沒進路也觸發；
            // 交集長度門檻擋擦角（centerlineQualifying）。
            // 顯示多邊形真裁剪（clipDisplay），段數封頂由
            // appendCandidate/nearestSegments 依距離取最近。
            var displayedIdx: Set<Int> = []
            for q in Self.centerlineQualifying(
                polys: candidatePolys,
                maxM: Parameters.roadExitM) {
                nearest = min(nearest ?? .infinity, q.near)
                for idx in candidatePolys.indices
                where !displayedIdx.contains(idx) {
                    let poly = candidatePolys[idx]
                    let lats = poly.map(\.lat)
                    let fwds = poly.map(\.fwd)
                    // 貢獻交集者畫；節點恰在中心線的相鄰段
                    // （邊壓中心線、本身無交集）fwd 與合格
                    // 區間重疊也畫，路面顯示不缺一塊。
                    let touches = (lats.min() ?? 1) <= 0
                        && (lats.max() ?? -1) >= 0
                        && (fwds.min() ?? .infinity) <= q.hi
                        && (fwds.max() ?? -.infinity) >= q.lo
                    guard q.polyIdx.contains(idx) || touches
                    else { continue }
                    displayedIdx.insert(idx)
                    let clipped = Self.clipDisplay(poly)
                    if clipped.count >= 3 {
                        appendCandidate(Segment(
                            polygon: clipped, nearestM: q.near,
                            widthSource: way.widthSource,
                            widthM: way.widthM))
                    }
                }
            }
            // 已在路面內但交集未達門檻（擦角入路）：仍畫
            // 該段 nearest=0，不讓 onRoad 無圖對照。
            for idx in insideIdx
            where !displayedIdx.contains(idx) {
                let clipped = Self.clipDisplay(
                    candidatePolys[idx])
                if clipped.count >= 3 {
                    appendCandidate(Segment(
                        polygon: clipped, nearestM: 0,
                        widthSource: way.widthSource,
                        widthM: way.widthM))
                }
            }
        }
        // 修剪本輪未見路段的遲滯狀態（重查換幾何/路段消失
        // 不留舊狀態，狀態量≤本輪路段數）。
        angleState = angleState.filter {
            seenSegments.contains($0.key)
        }
        // onRoad 時 nearest 恆 0，但靠 onRoad 欄與路緣
        // 貼腳（同樣 nearest=0）區分。
        return (nearestSegments(out),
                onRoad ? 0 : nearest, onRoad)
    }

    /// 精度遲滯：未精確時須同時達到進入門檻才轉精確；
    /// 已精確時誤差漲過退出門檻才降級。朝向誤差未知
    /// 一律不精確（fail-closed）。
    static func updatePreciseLatch(previous: Bool,
                                   accuracyM: Double,
                                   headingAccuracyDeg: Double?)
        -> Bool {
        guard let headingAccuracyDeg else { return false }
        if previous {
            return accuracyM <= Parameters.gpsExitAccuracyM
                && headingAccuracyDeg
                    <= Parameters.headingExitAccuracyDeg
        }
        return accuracyM <= Parameters.gpsExtendMaxAccuracyM
            && headingAccuracyDeg
                <= Parameters.headingExtendMaxAccuracyDeg
    }

    /// 車路遲滯：最近邊 ≤9.5m 進入提示，已進入時
    /// >10.5m 或消失才退出，避免 10m 邊界抖動時提示與
    /// 雷達縮放閃爍（evaluate 回報至 10.5m 不截斷）。
    static func updateRoadLatch(previous: Bool,
                                nearestM: Double?) -> Bool {
        guard let nearestM, nearestM.isFinite else { return false }
        return nearestM <= (previous ? Parameters.roadExitM
                                     : Parameters.roadEnterM)
    }

    /// 顯示延伸狀態：hasRoad 為提示遲滯閂，extendedSince
    /// 非 nil 表示雷達已延伸到 10m，absentSince 為車路
    /// 消失後 hold 起點（hold 期間只維持縮放，不宣稱有路）。
    struct RoadDisplayState: Equatable {
        var hasRoad = false
        var extendedSince: TimeInterval? = nil
        var absentSince: TimeInterval? = nil
        var extended: Bool { extendedSince != nil }
    }

    /// 顯示遲滯一步：進入 9.5m、退出 10.5m（updateRoadLatch），
    /// 精確且有路才延伸；車路消失（>10.5m/nil）後 hold
    /// roadHoldS 秒才縮回 6m，hold 內回到 ≤10.5m 直接
    /// 恢復、不必重進 9.5m；hold 到期後回來須重進 9.5m。
    /// 精度喪失立即縮回不 hold（多邊形已不可信）。
    static func roadDisplayStep(previous: RoadDisplayState,
                                nearestM: Double?,
                                precise: Bool,
                                now: TimeInterval)
        -> RoadDisplayState {
        var s = previous
        if let absent = s.absentSince,
           now - absent >= Parameters.roadHoldS {
            s.hasRoad = false
            s.extendedSince = nil; s.absentSince = nil
        }
        s.hasRoad = updateRoadLatch(
            previous: s.hasRoad || s.absentSince != nil,
            nearestM: nearestM)
        if s.hasRoad && precise {
            if s.extendedSince == nil { s.extendedSince = now }
            s.absentSince = nil
        } else if s.extendedSince != nil && precise && !s.hasRoad {
            if s.absentSince == nil { s.absentSince = now }
            if now - (s.absentSince ?? now) >= Parameters.roadHoldS {
                s.extendedSince = nil; s.absentSince = nil
            }
        } else {
            s.extendedSince = nil; s.absentSince = nil
        }
        return s
    }

    /// 距離文案依不確定度分級，禁止假精確 0.1m：
    /// 不確定度 ≈ hypot(GPS誤差, 距離×sin(朝向誤差))。
    /// 精確且不確定度 ≤1.5m 才報整數公尺；其餘報整數
    /// 區間；不確定度 >10m 或朝向誤差未知只說無法定距。
    /// 文案區分 nearest=0 的混同狀態：onRoad（原點在
    /// 路面內）/ 路緣貼腳或身旁（未判定在車道上）/
    /// 接近中。onRoad 誤差大時只說「可能」，不報距離。
    static func distanceText(nearestM: Double,
                             accuracyM: Double,
                             headingAccuracyDeg: Double?,
                             precise: Bool,
                             onRoad: Bool = false) -> String {
        let nearest = max(nearestM, 0)
        guard let headingAccuracyDeg else {
            return onRoad
                ? "可能已在車道上（朝向誤差未知，位置不精確）"
                : "附近可能有車路（朝向誤差未知，無法定距，位置不精確）"
        }
        let lateral = nearest
            * sin(min(headingAccuracyDeg, 90) * .pi / 180)
        let uncertainty = hypot(accuracyM, lateral)
        guard uncertainty.isFinite, uncertainty <= 10 else {
            return onRoad
                ? "可能已在車道上（定位/朝向誤差大，位置不精確）"
                : "附近可能有車路（定位/朝向誤差大，無法定距，位置不精確）"
        }
        if onRoad {
            return precise
                ? "可能已在車道上，請留意車輛（地圖估計）"
                : "可能已在車道上（定位或朝向誤差較大，僅供參考）"
        }
        if precise, uncertainty <= 1.5 {
            if nearest < 1 {
                // nearest≈0 但原點不在路面內：路緣貼腳/
                // 身旁或斜交走廊重疊，不可說已在車道上。
                return "車路邊緣已在腳邊或身旁，請留意（未判定在車道上）"
            }
            return "前方車路最近邊約 \(Int(nearest.rounded())) 公尺，請留意"
        }
        let lo = max(0, Int((nearest - uncertainty).rounded(.down)))
        let hi = Int((nearest + uncertainty).rounded(.up))
        return precise
            ? "前方車路最近邊約 \(lo)–\(hi) 公尺，請留意"
            : "附近可能有車路，約 \(lo)–\(hi) 公尺（誤差大，位置不精確）"
    }
}

@MainActor
final class RoadAheadService: NSObject, CLLocationManagerDelegate {
    var onState: ((RoadAhead.State) -> Void)?
    private(set) var state = RoadAhead.State.off
    private var manager: CLLocationManager?
    private var running = false
    private var generation = 0
    private var ways: [RoadAhead.Way] = []
    private var queryCenter: CLLocationCoordinate2D?
    // lastAttemptAt 只做最小查詢間隔節流，不是快取寫入；
    // 快取（ways/queryCenter/lastSuccessAt）只在查詢成功時寫，
    // 失敗不寫，免得失敗把重試擋在快取期限外。
    private var lastAttemptAt: TimeInterval = -1e9
    private var lastSuccessAt: TimeInterval = -1e9
    private var backoffUntil: TimeInterval = 0
    private var failStreak = 0
    private var endpointIndex = 0
    private var task: URLSessionDataTask?
    private var lastLoc: CLLocation?
    private var lastLocAt: TimeInterval = -1e9
    private var headingDeg: Double?
    private var headingAccuracyDeg: Double?
    private var headingAt: TimeInterval = -1e9
    private var headingTimestamp: Date?
    private var useCourse = false
    private var courseCandidateSince: TimeInterval?
    private var expiryTimer: Timer?
    private var pendingState: RoadAhead.State?
    // 定位失敗/未授權閂：失敗後計時器 recompute 不得拿
    // 失敗前的定位/朝向把道路層復活；失敗後的新定位
    // （lastLocAt > failureAt）才解閂，重新授權本身不解。
    private var failureAt: TimeInterval?
    private var failureStatus = "poorGPS"
    private var failureText = ""
    private var queryStatus = "idle"
    private var extendedSince: TimeInterval?
    private var absentSince: TimeInterval?
    // 精度/車路遲滯閂（updatePreciseLatch/updateRoadLatch）
    private var isPreciseLatched = false
    private var hasRoadLatched = false
    // 每路段角度遲滯狀態（nextAngleMode），stop 時清
    private var angleState:
        [RoadAhead.SegmentKey: RoadAhead.AngleMode] = [:]
    private var lastEmitAt: TimeInterval = 0
    // 熱/低電量降載（第18項）：appliedLoad 為已套用到
    // manager 的參數；計時器每秒與每次 recompute/maybeQuery
    // 前刷新比對，變化才重設 GPS/停更/恢復。recompute
    // 節流：lastRecomputeAt＋尾隨補跑，heading 高頻回呼
    // 不再每筆都全掃 evaluate（發布節流擋不住計算）。
    private var appliedLoad: RoadAhead.LoadParams?
    private var lastRecomputeAt: TimeInterval = -1e9
    private var trailingRecompute: Task<Void, Never>?
    private var now: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func requestAuthorizationIfNeeded() {
        let m = ensureManager()
        if m.authorizationStatus == .notDetermined {
            m.requestWhenInUseAuthorization()
        }
    }
    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let m = CLLocationManager()
        m.delegate = self
        // GPS 耗電分級（第18項）：desiredAccuracy/
        // pausesAutomatically 依熱/低電量降載表，
        // 不再恆 Best＋永不暫停。distanceFilter 維持
        // None：抑制回呼會讓靜止使用者假定位過期；
        // 省電靠精度分級與 critical 停更。
        let load = currentLoadParams()
        appliedLoad = load
        m.desiredAccuracy = load.desiredAccuracyM
        m.distanceFilter = kCLDistanceFilterNone
        // 不設 headingFilter：靜止/緩轉時 3° filter 不回呼，
        // headingAt 會假過期誤判朝向不明；無 filter 持續
        // 回呼，過期才真代表羅盤停更。羅盤本身便宜，
        // CPU 由 recompute 節流把關（第18項）。
        m.headingFilter = kCLHeadingFilterNone
        m.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
        m.allowsBackgroundLocationUpdates = false
        manager = m
        return m
    }

    private func currentLoadParams() -> RoadAhead.LoadParams {
        RoadAhead.loadParams(
            thermal: ProcessInfo.processInfo.thermalState,
            lowPower: ProcessInfo.processInfo
                .isLowPowerModeEnabled)
    }

    /// 熱/低電量變化時套用降載（第18項）。計時器每秒
    /// 輪詢（critical 停定位後無回呼，靠計時器偵測
    /// 恢復）；參數未變即 no-op，不重設 manager。
    /// critical：停定位/羅盤、縮回 6m 明示（查詢由
    /// maybeQuery 的 suspended 閘門擋下，在途查詢
    /// 背景 parse 有界、不取消）；恢復：重啟定位，
    /// 等新 fix 進來才 recompute，不拿停更前舊值復活。
    private func refreshLoadParams() {
        let load = currentLoadParams()
        guard load != appliedLoad else { return }
        let wasSuspended = appliedLoad?.suspended ?? false
        appliedLoad = load
        guard let manager else { return }
        manager.desiredAccuracy = load.desiredAccuracyM
        manager.pausesLocationUpdatesAutomatically =
            load.pausesAutomatically
        guard running else { return }
        if load.suspended {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
            extendedSince = nil; absentSince = nil
            emit(status: "waiting",
                 text: "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺")
        } else if wasSuspended {
            // 停更期間的定位/朝向已過期，清掉等新回呼，
            // 不讓恢復瞬間拿舊投影冒充即時。
            lastLoc = nil; lastLocAt = -1e9
            headingDeg = nil; headingAccuracyDeg = nil
            headingAt = -1e9; headingTimestamp = nil
            if manager.authorizationStatus == .authorizedWhenInUse
                || manager.authorizationStatus
                    == .authorizedAlways {
                manager.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    manager.startUpdatingHeading()
                }
            }
            emit(status: "waiting",
                 text: "前方車路：溫度恢復，定位中…")
        }
    }
    func start() {
        guard !running else { return }
        running = true; generation += 1
        failureAt = nil; pendingState = nil
        let m = ensureManager()
        refreshLoadParams()
        // critical 降載中不啟動定位（第18項），計時器
        // 偵測溫度恢復後由 refreshLoadParams 重啟。
        if appliedLoad?.suspended != true,
           m.authorizationStatus == .authorizedWhenInUse
            || m.authorizationStatus == .authorizedAlways {
            m.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                m.startUpdatingHeading()
            }
        }
        emit(status: "waiting",
             text: appliedLoad?.suspended == true
                ? "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺"
                : "前方車路：定位中…")
        // 過期計時器：靜止/GPS斷訊/羅盤停更/背景PiP時
        // 道路層過期縮回6m，不凍結冒充即時。
        expiryTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.running else { return }
                // 熱/低電量輪詢（第18項）：critical 停
                // 定位後無回呼，靠此偵測恢復並重啟。
                self.refreshLoadParams()
                self.flushPending()
                // 到期主動重試：快取 TTL 到期或失敗退避結束時，
                // 即使靜止沒有新定位回呼也由計時器發起重查，
                // 不等下一次定位更新。定位太舊（>TTL）不拿舊
                // 座標查；查回的幾何仍受定位新鮮度與空間有效
                // 半徑把關，不會拿舊位置的結果冒充即時。
                if let loc = self.lastLoc {
                    self.maybeQuery(
                        loc, locAgeS: self.now - self.lastLocAt)
                }
                self.recompute()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        expiryTimer = t
    }
    func stop() {
        guard running else {
            state = .off; onState?(state); return
        }
        running = false; generation += 1
        expiryTimer?.invalidate(); expiryTimer = nil
        trailingRecompute?.cancel(); trailingRecompute = nil
        lastRecomputeAt = -1e9
        pendingState = nil; failureAt = nil
        task?.cancel(); task = nil
        lastSuccessAt = -1e9
        // 退避/熔斷/最小間隔/當前站不因關閉而重置：
        // 開關來回切不得繞過 429 退避或熔斷冷卻。
        // 這裡只保留時間與計數，不留座標/快取（下方清）。
        queryStatus = now < backoffUntil
            ? "circuitOpen retryIn=\(Int((backoffUntil - now).rounded(.up)))s"
            : "idle"
        manager?.stopUpdatingLocation()
        manager?.stopUpdatingHeading()
        ways = []; queryCenter = nil; lastLoc = nil
        lastLocAt = -1e9; headingDeg = nil
        headingAccuracyDeg = nil; headingAt = -1e9
        headingTimestamp = nil
        useCourse = false; courseCandidateSince = nil
        extendedSince = nil; absentSince = nil
        isPreciseLatched = false; hasRoadLatched = false
        angleState = [:]
        state = .off; onState?(state)
    }

    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        // 以 fix 本身的 timestamp 計齡，不用收到時間：
        // 快取舊 fix 剛送達不得冒充即時定位。
        let age = Date().timeIntervalSince(loc.timestamp)
        let valid = loc.horizontalAccuracy.isFinite
            && loc.horizontalAccuracy >= 0
            && CLLocationCoordinate2DIsValid(loc.coordinate)
            && age >= -1
            && age <= RoadAhead.Parameters.locExpiryS
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            // 比已存 fix 舊的亂序回呼直接丟，不覆蓋不續命。
            if let prev = self.lastLoc,
               loc.timestamp < prev.timestamp { return }
            guard valid else {
                // 無效/過期 fix：清舊值，不沿用上一筆定位。
                self.lastLoc = nil; self.lastLocAt = -1e9
                self.useCourse = false
                self.courseCandidateSince = nil
                self.recompute()
                return
            }
            self.lastLoc = loc
            // 換算到 uptime 基準：過期從 fix 時刻起算。
            self.lastLocAt = self.now - max(age, 0)
            self.maybeQuery(loc)
            self.recompute()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        // 真北優先；只有磁北時未校磁偏，灌入不確定度
        // （見 magneticDeclinationUncertaintyDeg），不得
        // 當真北進精確門檻。
        let isTrue = h.trueHeading >= 0
        let deg = isTrue ? h.trueHeading : h.magneticHeading
        let acc = h.headingAccuracy
            + (isTrue ? 0
               : RoadAhead.Parameters
                   .magneticDeclinationUncertaintyDeg)
        let age = Date().timeIntervalSince(h.timestamp)
        let valid = deg.isFinite && deg >= 0 && deg < 360
            && h.headingAccuracy.isFinite
            && h.headingAccuracy >= 0
            && age >= -1
            && age <= RoadAhead.Parameters.headingExpiryS
        let stamp = h.timestamp
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            if let prev = self.headingTimestamp,
               stamp < prev { return }
            guard valid else {
                // 無效/過期羅盤：清舊朝向，不沿用上一筆。
                self.headingDeg = nil
                self.headingAccuracyDeg = nil
                self.headingAt = -1e9
                self.headingTimestamp = nil
                self.recompute()
                return
            }
            // 羅盤精度一併記錄（延伸門檻15°，recompute把關）；
            // 轉身即時重投影，不重查。headingAt 從量測時刻
            // 起算，不用收到時間續命。
            self.headingDeg = deg
            self.headingAccuracyDeg = acc
            self.headingAt = self.now - max(age, 0)
            self.headingTimestamp = stamp
            self.recompute()
        }
    }
    nonisolated func locationManager(
        _ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            // 定位/羅盤失敗：清舊值，過期計時器不得把
            // 失敗前的定位/朝向復活成道路層。
            self.lastLoc = nil; self.lastLocAt = -1e9
            self.headingDeg = nil; self.headingAccuracyDeg = nil
            self.headingAt = -1e9; self.headingTimestamp = nil
            self.useCourse = false; self.courseCandidateSince = nil
            self.queryStatus = "locationError"
            self.latchFailure(
                status: "poorGPS",
                text: "前方車路：定位失敗，道路層已縮回 6 公尺")
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(
        _ m: CLLocationManager) {
        let s = m.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, self.running else { return }
            if s == .authorizedWhenInUse || s == .authorizedAlways {
                // 重新授權不直接解閂：等授權後的新定位
                // （lastLocAt > failureAt）才解，舊輸入不復活。
                // critical 降載中不啟動（第18項），恢復時
                // refreshLoadParams 會重啟。
                self.refreshLoadParams()
                guard self.appliedLoad?.suspended != true
                else { return }
                self.manager?.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    self.manager?.startUpdatingHeading()
                }
            } else if s == .denied || s == .restricted {
                self.latchFailure(status: "error",
                                  text: "前方車路：定位未授權")
            }
        }
    }

    private func maybeQuery(_ loc: CLLocation,
                            locAgeS: TimeInterval = 0) {
        // 失敗閂未解（無失敗後的新定位）不查：計時器拿
        // 失敗前座標重查等於把失敗狀態復活。
        if let failureAt, lastLocAt <= failureAt { return }
        // 熱/低電量降載（第18項）：critical 不查詢
        // （網路＋parse 熱成本），其餘依降載表拉長
        // 最小查詢間隔；快取沿用至 TTL 到期縮回 6m。
        let wasSuspended = appliedLoad?.suspended ?? false
        refreshLoadParams()
        let load = appliedLoad ?? currentLoadParams()
        // 剛從 critical 恢復：手上 loc 是停更前座標，
        // 不拿它查詢，等新 fix 進來。
        guard !load.suspended, !wasSuspended else { return }
        let acc = loc.horizontalAccuracy
        guard acc >= 0, acc <= RoadAhead.Parameters.gpsQueryMaxAccuracyM,
              locAgeS <= RoadAhead.Parameters.cacheTTLS,
              now >= backoffUntil, task == nil,
              now - lastAttemptAt
                >= max(RoadAhead.Parameters.queryMinIntervalS,
                       load.queryMinIntervalS)
        else { return }
        // 快取未逾統一 TTL 且未移動達重查觸發距離才不查；
        // TTL 一到期（靜止也一樣）或移動達觸發距離即重查，
        // 顯示期限與重查期限同值，無死區。
        if let center = queryCenter,
           now - lastSuccessAt <= RoadAhead.Parameters.cacheTTLS {
            let d = loc.distance(from: CLLocation(
                latitude: center.latitude,
                longitude: center.longitude))
            if d < RoadAhead.effectiveMoveTriggerM(accuracyM: acc) {
                return
            }
        }
        // 只記 attempt 時間節流；不預寫快取錨點/時間，
        // 失敗時快取維持上次成功狀態（或無快取）。
        lastAttemptAt = now
        let endpoint = RoadAhead.endpoints[
            endpointIndex % RoadAhead.endpoints.count]
        let host = URL(string: endpoint)?.host ?? endpoint
        queryStatus = "querying \(host)"
        let lat = (loc.coordinate.latitude * 1e5).rounded() / 1e5
        let lon = (loc.coordinate.longitude * 1e5).rounded() / 1e5
        // 第19項：relation 路面（multipolygon）一併查；
        // 帶限制標籤的父 relation 以 out body 附成員清單，
        // parse 把限制併入成員 way。regex 不分大小寫、
        // 容忍頭尾空白與 living-street 變體，正規化在
        // parse/accept 再把關。
        let roadRe = "^ *(trunk|trunk_link|primary|primary_link|"
            + "secondary|secondary_link|tertiary|tertiary_link|"
            + "unclassified|residential|living[ _-]street|service) *$"
        let q = """
        [out:json][timeout:5][maxsize:2097152];\
        (way(around:30,\(lat),\(lon))["highway"~"\(roadRe)",i];\
        way(around:30,\(lat),\(lon))["area:highway"~"\(roadRe)",i];\
        rel(around:30,\(lat),\(lon))["area:highway"~"\(roadRe)",i];\
        rel(around:30,\(lat),\(lon))["highway"~"\(roadRe)",i];)->.roads;\
        rel(bw.roads)[~"^(access|vehicle|motor_vehicle|motorcycle|bridge|tunnel|covered|indoor|location|layer|level|motorroad|expressway)(:.*)?$"~"."] out body qt;\
        .roads out geom qt;
        """
        var req = URLRequest(url: URL(string: endpoint)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/x-www-form-urlencoded",
                     forHTTPHeaderField: "Content-Type")
        req.setValue("PedestrianAlert/0.1.2 (personal)",
                     forHTTPHeaderField: "User-Agent")
        req.httpBody = ("data=" + (q.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? ""))
            .data(using: .utf8)
        let gen = generation
        let center = CLLocationCoordinate2D(latitude: lat,
                                            longitude: lon)
        task = URLSession.shared.dataTask(with: req) {
            [weak self] data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let retry = RoadAhead.parseRetryAfterS(
                (resp as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Retry-After"))
            // parse 在 URLSession 背景佇列做（第18項）：
            // JSON 解析/幾何封頂不佔 MainActor，警告顯示
            // 不被 2MiB 回應卡住；只把封頂後 [Way]
            // （Sendable）帶回主執行緒套用。
            let parsed: [RoadAhead.Way]? = code == 200
                ? data.flatMap { Self.parse($0, center: center) }
                : nil
            Task { @MainActor [weak self] in
                guard let self, self.running,
                      self.generation == gen else { return }
                self.task = nil
                guard code == 200, let parsed
                else {
                    self.failStreak += 1
                    let wait = RoadAhead.failureWaitS(
                        code: code, retryAfterS: retry,
                        streak: self.failStreak,
                        jitter01: Double.random(in: 0...1))
                    // 熔斷開啟後退避結束只放行單次探測
                    // （task==nil + backoffUntil 雙閘），
                    // 探測再失敗 streak 續增、等待續拉長，
                    // 成功才清 streak 閉合。換站也在退避
                    // 之後，不拿備援站繞限流。
                    if RoadAhead.shouldRotateEndpoint(code: code) {
                        self.endpointIndex = (self.endpointIndex + 1)
                            % RoadAhead.endpoints.count
                    }
                    let nextHost = URL(string: RoadAhead.endpoints[
                        self.endpointIndex])?.host ?? ""
                    self.queryStatus = self.failStreak
                        >= RoadAhead.Parameters.circuitOpenStreak
                        ? "circuitOpen error\(code) retryIn=\(Int(wait.rounded(.up)))s next=\(nextHost)"
                        : "error\(code) retryIn=\(Int(wait.rounded(.up)))s next=\(nextHost)"
                    self.backoffUntil = self.now + wait
                    // 失敗不寫快取：不更新 lastSuccessAt/
                    // queryCenter/ways。舊成功資料沿用至統一
                    // TTL 或空間有效半徑到期，逾限 recompute
                    // 縮回6m 判 waiting（不假裝 noRoad）；
                    // 退避結束由到期計時器主動重試。
                    self.recompute(force: true)
                    return
                }
                self.failStreak = 0
                self.queryStatus = "ok ways=\(parsed.count) \(host) widthSrc="
                    + RoadAhead.widthSourceSummary(ways: parsed)
                self.lastSuccessAt = self.now
                self.ways = parsed
                self.queryCenter = center
                self.recompute(force: true)
            }
        }
        task?.resume()
    }

    /// 背景 parse（第18項）：nonisolated，只在 URLSession
    /// completion 佇列呼叫，不佔 MainActor。輸入全有界：
    /// 回應位元組/elements/ways/每way點數/總點數封頂
    /// （Parameters），長 way 只留 keepRadiusM 內幾何
    /// 加進出邊界鄰點（跨越段兩端都在半徑外時留該段），
    /// 超每way上限均勻抽稀；截斷前依離查詢中心最近
    /// 距離排序，被截的只可能是遠處幾何。
    nonisolated private static func parse(
        _ data: Data, center: CLLocationCoordinate2D)
        -> [RoadAhead.Way]? {
        let p = RoadAhead.Parameters.self
        guard data.count <= p.maxResponseBytes,
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              obj["remark"] == nil,
              let elements = obj["elements"] as? [[String: Any]]
        else { return nil }
        let cosLat = cos(center.latitude * .pi / 180)
        func enuOf(_ geom: [[String: Any]]) -> [RoadAhead.ENU] {
            geom.compactMap {
                guard let la = $0["lat"] as? Double,
                      let lo = $0["lon"] as? Double,
                      la.isFinite, lo.isFinite,
                      abs(la) <= 90, abs(lo) <= 180
                else { return nil }
                return RoadAhead.ENU(
                    e: (lo - center.longitude) * 111320 * cosLat,
                    n: (la - center.latitude) * 110540)
            }
        }
        func tagsOf(_ el: [String: Any]) -> [String: String] {
            el["tags"] as? [String: String] ?? [:]
        }
        func idOf(_ el: [String: Any]) -> Int64 {
            (el["id"] as? NSNumber)?.int64Value ?? 0
        }
        // 同一元素可能被兩段輸出重複（路面 relation 又是
        // 父 relation）：以 type+id 去重。父 relation 在
        // QL 先輸出，elements 封頂先截遠處 way 不截限制。
        var seen: Set<String> = []
        var wayEls: [[String: Any]] = []
        var relations: [[String: Any]] = []
        for el in elements.prefix(p.maxElements) {
            guard let type = el["type"] as? String,
                  type == "way" || type == "relation" else { continue }
            let key = type + ":" + String(idOf(el))
            if seen.contains(key) { continue }
            seen.insert(key)
            if type == "way" { wayEls.append(el) }
            else { relations.append(el) }
        }
        // 父 relation 限制標籤併入成員 way（第19項）：
        // route/multipolygon 等皆然；轉彎限制 relation 的
        // 限制不刪路，不併入。multipolygon 路面 relation
        // 若被拒，成員 way 仍帶其限制判定，不得繞過。
        var parentTags: [Int64: [String: String]] = [:]
        for rel in relations {
            let rtags = tagsOf(rel)
            let rtype = RoadAhead.enumTokens(
                RoadAhead.normalizedTags(rtags)["type"]).first ?? ""
            guard rtype != "restriction",
                  let members = rel["members"] as? [[String: Any]]
            else { continue }
            for m in members where m["type"] as? String == "way" {
                let mid = (m["ref"] as? NSNumber)?.int64Value ?? 0
                guard mid != 0 else { continue }
                parentTags[mid] = RoadAhead.mergeFilterTags(
                    base: parentTags[mid] ?? [:], extra: rtags)
            }
        }
        var candidates: [(way: RoadAhead.Way, minDistSq: Double)] = []
        func addCandidate(id: Int64, tags: [String: String],
                          raw: [RoadAhead.ENU], isArea: Bool) {
            guard raw.count >= 2 else { return }
            let keepSq = p.keepRadiusM * p.keepRadiusM
            var kept: [RoadAhead.ENU] = []
            var pendingOutside: RoadAhead.ENU?
            var lastWasInside = false
            var minDistSq = Double.infinity
            for i in raw.indices {
                let pt = raw[i]
                if i > 0 {
                    // 段到原點距離：跨越段排序/保留依據
                    let a = raw[i - 1]
                    let dx = pt.e - a.e, dy = pt.n - a.n
                    let lenSq = dx * dx + dy * dy
                    let t = lenSq > 0
                        ? min(max(-(a.e * dx + a.n * dy) / lenSq,
                                  0), 1) : 0
                    let cx = a.e + t * dx, cy = a.n + t * dy
                    minDistSq = min(minDistSq, cx * cx + cy * cy)
                }
                if pt.e * pt.e + pt.n * pt.n <= keepSq {
                    if let pending = pendingOutside,
                       kept.last != pending {
                        kept.append(pending)
                    }
                    pendingOutside = nil
                    kept.append(pt)
                    lastWasInside = true
                } else if lastWasInside {
                    kept.append(pt)  // 出口邊界鄰點
                    pendingOutside = pt
                    lastWasInside = false
                } else {
                    pendingOutside = pt
                }
            }
            if kept.count < 2 {
                // 無點在半徑內但段跨越半徑（長段兩端皆遠）：
                // 留最近段兩端，否則整條路被誤丟。
                guard minDistSq <= keepSq else { return }
                var best = 0
                var bestSq = Double.infinity
                for i in 1..<raw.count {
                    let a = raw[i - 1], b = raw[i]
                    let dx = b.e - a.e, dy = b.n - a.n
                    let lenSq = dx * dx + dy * dy
                    let t = lenSq > 0
                        ? min(max(-(a.e * dx + a.n * dy) / lenSq,
                                  0), 1) : 0
                    let cx = a.e + t * dx, cy = a.n + t * dy
                    let dSq = cx * cx + cy * cy
                    if dSq < bestSq { bestSq = dSq; best = i }
                }
                kept = [raw[best - 1], raw[best]]
            }
            if kept.count > p.maxPointsPerWay {
                let step = Double(kept.count - 1)
                    / Double(p.maxPointsPerWay - 1)
                kept = (0..<p.maxPointsPerWay).map {
                    kept[Int((Double($0) * step).rounded())]
                }
            }
            let ntags = RoadAhead.normalizedTags(tags)
            let estimate = RoadAhead
                .widthEstimateWithSource(tags: tags)
            candidates.append((way: .init(
                id: id,
                highway: RoadAhead.enumTokens(ntags["highway"]).first
                    ?? RoadAhead.enumTokens(
                        ntags["area:highway"]).first ?? "",
                widthM: estimate.widthM,
                enu: kept,
                isArea: isArea,
                widthSource: isArea ? .area : estimate.source),
                minDistSq: minDistSq))
        }
        // multipolygon 路面：outer 成員拼接成環（空 role 視
        // 為 outer），inner 洞不畫；成員自身過濾標籤併入
        // 逐段判定，成員分類非車路不得借 relation 通過。
        // 通過的成員 way 不再以中心線重複輸出。
        var consumed: Set<Int64> = []
        for rel in relations
        where RoadAhead.relationIsRoad(tags: tagsOf(rel)) {
            let rtags = tagsOf(rel)
            guard RoadAhead.accept(tags: rtags),
                  let members = rel["members"] as? [[String: Any]]
            else { continue }
            var segments: [[RoadAhead.ENU]] = []
            var segmentIds: [Int64] = []
            func collect(_ members: [[String: Any]], depth: Int) {
                for m in members {
                    let role = (m["role"] as? String) ?? ""
                    if role.trimmingCharacters(in: .whitespaces)
                        .lowercased() == "inner" { continue }
                    if m["type"] as? String == "relation",
                       depth < 2,
                       let sub = m["members"] as? [[String: Any]] {
                        collect(sub, depth: depth + 1)
                        continue
                    }
                    guard m["type"] as? String == "way",
                          let geom = m["geometry"]
                            as? [[String: Any]] else { continue }
                    let mtags = tagsOf(m)
                    var memberOk = RoadAhead.accept(tags:
                        RoadAhead.mergeFilterTags(
                            base: rtags, extra: mtags))
                    let nmt = RoadAhead.normalizedTags(mtags)
                    for key in ["highway", "area:highway"] {
                        if RoadAhead.enumTokens(nmt[key]).contains(
                            where: {
                                !RoadAhead.carHighways.contains($0)
                            }) { memberOk = false }
                    }
                    let enu = enuOf(geom)
                    guard memberOk, enu.count >= 2 else { continue }
                    segments.append(enu)
                    segmentIds.append(
                        (m["ref"] as? NSNumber)?.int64Value ?? 0)
                }
            }
            collect(members, depth: 0)
            // 端點拼接：OSM 共用節點座標相同，逐段接龍
            // （含反向）；接不成的段自成一環近似路面。
            var rings: [[RoadAhead.ENU]] = []
            while !segments.isEmpty {
                var ring = segments.removeFirst()
                var changed = true
                while changed,
                      ring.first?.e != ring.last?.e
                        || ring.first?.n != ring.last?.n {
                    changed = false
                    for i in segments.indices {
                        let seg = segments[i]
                        if seg.first?.e == ring.last?.e,
                           seg.first?.n == ring.last?.n {
                            ring += seg.dropFirst()
                        } else if seg.last?.e == ring.last?.e,
                                  seg.last?.n == ring.last?.n {
                            ring += seg.reversed().dropFirst()
                        } else if seg.last?.e == ring.first?.e,
                                  seg.last?.n == ring.first?.n {
                            ring = Array(seg.dropLast()) + ring
                        } else if seg.first?.e == ring.first?.e,
                                  seg.first?.n == ring.first?.n {
                            ring = Array(seg.reversed().dropLast())
                                + ring
                        } else { continue }
                        segments.remove(at: i)
                        changed = true
                        break
                    }
                }
                if ring.count >= 3 { rings.append(ring) }
            }
            if !rings.isEmpty {
                consumed.formUnion(segmentIds)
                for ring in rings {
                    addCandidate(id: idOf(rel), tags: rtags,
                                 raw: ring, isArea: true)
                }
            }
        }
        for el in wayEls {
            let id = idOf(el)
            guard !consumed.contains(id),
                  let geom = el["geometry"] as? [[String: Any]]
            else { continue }
            var tags = tagsOf(el)
            if let parent = parentTags[id] {
                tags = RoadAhead.mergeFilterTags(
                    base: tags, extra: parent)
            }
            guard RoadAhead.accept(tags: tags) else { continue }
            let ntags = RoadAhead.normalizedTags(tags)
            let isArea = ntags["area:highway"] != nil
                || RoadAhead.enumTokens(ntags["area"]).contains(
                    where: { $0 == "yes" || $0 == "true" })
            addCandidate(id: id, tags: tags, raw: enuOf(geom),
                         isArea: isArea)
        }
        candidates.sort { $0.minDistSq < $1.minDistSq }
        var out: [RoadAhead.Way] = []
        var totalPoints = 0
        for candidate in candidates {
            if out.count >= p.maxWays { break }
            if totalPoints + candidate.way.enu.count
                > p.maxTotalPoints { continue }
            totalPoints += candidate.way.enu.count
            out.append(candidate.way)
        }
        return out
    }

    /// recompute 節流（第18項）：heading 無 filter 高頻
    /// 回呼＋定位回呼＋計時器原本每筆都全掃 evaluate，
    /// 發布節流擋不住計算。依降載表最小間隔
    /// （nominal 0.2s…serious 1s）合併，尾隨補跑保證
    /// 最後一筆朝向/定位不被吞；查詢完成等低頻事件
    /// 用 force 即時（頻率已被查詢間隔封頂）。
    /// critical 降載中不投影，明示暫停縮回 6m。
    private func recompute(force: Bool = false) {
        guard running else { return }
        refreshLoadParams()
        let load = appliedLoad ?? currentLoadParams()
        if load.suspended {
            trailingRecompute?.cancel()
            trailingRecompute = nil
            extendedSince = nil; absentSince = nil
            // 明示但不逐秒重發同一狀態洗新鮮度錨點：
            // 同文案且錨點未近過期就跳過。
            let text = "前方車路：裝置過熱，道路層已暫停並縮回 6 公尺"
            if state.statusText != text
                || now - state.updatedUptime
                    >= RoadAhead.Parameters.freshnessWindowS / 2 {
                emit(status: "waiting", text: text)
            }
            return
        }
        let elapsed = now - lastRecomputeAt
        if !force, elapsed < load.recomputeIntervalS {
            if trailingRecompute == nil {
                let delay = load.recomputeIntervalS - elapsed
                trailingRecompute = Task { @MainActor [weak self] in
                    try? await Task.sleep(
                        nanoseconds: UInt64(delay * 1e9))
                    guard !Task.isCancelled, let self,
                          self.running else { return }
                    self.trailingRecompute = nil
                    self.recompute()
                }
            }
            return
        }
        trailingRecompute?.cancel()
        trailingRecompute = nil
        lastRecomputeAt = now
        recomputeNow()
    }

    private func recomputeNow() {
        guard running else { return }
        // 失敗不復活：無失敗後的新定位時，計時器/羅盤
        // recompute 一律維持失敗狀態，不拿失敗前輸入重算
        // 道路層。新定位（fix 時刻 > 失敗時刻）才解閂。
        if let failureAt {
            if lastLocAt > failureAt {
                self.failureAt = nil
            } else {
                extendedSince = nil; absentSince = nil
                emit(status: failureStatus, text: failureText,
                     anchor: failureAt)
                return
            }
        }
        guard let loc = lastLoc else {
            emit(status: "waiting", text: "前方車路：定位中…")
            return
        }
        let acc = loc.horizontalAccuracy
        // 過期：定位回呼停更>5s（靜止/GPS斷/背景）縮回6m
        guard acc >= 0, now - lastLocAt <= RoadAhead.Parameters.locExpiryS
        else {
            extendedSince = nil; absentSince = nil
            isPreciseLatched = false; hasRoadLatched = false
            emit(status: "poorGPS",
                 text: "前方車路：定位過期，道路層已縮回 6 公尺",
                 accuracy: acc >= 0 ? acc : nil,
                 anchor: max(lastLocAt, 0))
            return
        }
        // 朝向：course↔羅盤遲滯＋speedAccuracy 把關，
        // 防速度在門檻附近抖動時朝向來源來回跳變。
        // 進：速度下界≥1.2 且持續1s（單筆尖峰不切）；
        // 退：速度上界<0.7、速度/精度無效或 course 無效，
        // 立即退回羅盤。羅盤舊值>5s過期不用。
        let p = RoadAhead.Parameters.self
        let speedValid = loc.speed.isFinite && loc.speed >= 0
            && loc.speedAccuracy.isFinite
            && loc.speedAccuracy >= 0
            && loc.speedAccuracy <= p.courseMaxSpeedAccuracyMps
        let courseValid = loc.course.isFinite
            && loc.course >= 0 && loc.course < 360
            && loc.courseAccuracy.isFinite
            && loc.courseAccuracy >= 0
            && loc.courseAccuracy <= p.courseMaxAccuracyDeg
        if !speedValid || !courseValid
            || loc.speed + loc.speedAccuracy
                < p.courseExitSpeedMps {
            useCourse = false; courseCandidateSince = nil
        } else if !useCourse {
            if loc.speed - loc.speedAccuracy
                >= p.courseEnterSpeedMps {
                // 以 fix 時刻計持續：同一筆 fix 被計時器/
                // 羅盤重算多次不算持續，須有後續 fix 證明。
                if courseCandidateSince == nil {
                    courseCandidateSince = lastLocAt
                } else if lastLocAt - (courseCandidateSince ?? lastLocAt)
                    >= p.courseEnterSustainS {
                    useCourse = true; courseCandidateSince = nil
                }
            } else {
                courseCandidateSince = nil
            }
        }
        var heading: Double? = nil
        var headingAcc: Double? = nil
        if useCourse, courseValid {
            heading = loc.course; headingAcc = loc.courseAccuracy
        } else if now - headingAt <= p.headingExpiryS {
            heading = headingDeg; headingAcc = headingAccuracyDeg
        }
        // 本次投影的新鮮度錨點：定位與所用朝向來源取舊者
        // （course 來自同一筆 fix，錨點即 lastLocAt）。
        let anchor = min(lastLocAt,
                         (useCourse && courseValid)
                             ? lastLocAt : headingAt)
        guard let heading else {
            extendedSince = nil; absentSince = nil
            isPreciseLatched = false; hasRoadLatched = false
            emit(status: "headingUnknown",
                 text: "前方車路：朝向不明或過期，不畫道路",
                 accuracy: acc, anchor: max(anchor, 0))
            return
        }
        guard let center = queryCenter,
              now - lastSuccessAt <= RoadAhead.Parameters.cacheTTLS
        else {
            extendedSince = nil; absentSince = nil
            isPreciseLatched = false; hasRoadLatched = false
            emit(status: "waiting",
                 text: "前方車路：地圖資料過期或查詢中，維持 6 公尺",
                 accuracy: acc, heading: heading,
                 headingAcc: headingAcc, anchor: anchor)
            return
        }
        // 空間過期：已離開查詢覆蓋範圍（前方10m超出查詢
        // 半徑），舊幾何查不到路不代表沒路，判 waiting
        // 等重查，不輸出假 noRoad、不畫舊幾何。
        let distFromCenter = loc.distance(from: CLLocation(
            latitude: center.latitude, longitude: center.longitude))
        guard distFromCenter
                <= RoadAhead.Parameters.cacheValidRadiusM
        else {
            extendedSince = nil; absentSince = nil
            isPreciseLatched = false; hasRoadLatched = false
            emit(status: "waiting",
                 text: "前方車路：已離開查詢範圍，重新查詢中，維持 6 公尺",
                 accuracy: acc, heading: heading,
                 headingAcc: headingAcc, anchor: anchor)
            return
        }
        let cosLat = cos(center.latitude * .pi / 180)
        let userE = (loc.coordinate.longitude - center.longitude)
            * 111320 * cosLat
        let userN = (loc.coordinate.latitude - center.latitude) * 110540
        let (segs, nearest, onRoad) = RoadAhead.evaluate(
            ways: ways, userE: userE, userN: userN,
            headingDeg: heading, angleState: &angleState)
        // 顯示條件帶遲滯：最近邊 ≤9.5m 進入、>10.5m 退出
        // 並 hold 3s 才縮回（roadDisplayStep）；精度進入
        // GPS≤5m/朝向≤15°、退出 6.5m/20°，門檻邊抖動
        // 不閃爍。精確才畫多邊形，不精確仍給區間距離與
        // 可見狀態（主畫面膠囊）。
        isPreciseLatched = RoadAhead.updatePreciseLatch(
            previous: isPreciseLatched, accuracyM: acc,
            headingAccuracyDeg: headingAcc)
        let precise = isPreciseLatched
        let display = RoadAhead.roadDisplayStep(
            previous: .init(hasRoad: hasRoadLatched,
                            extendedSince: extendedSince,
                            absentSince: absentSince),
            nearestM: nearest, precise: precise, now: now)
        hasRoadLatched = display.hasRoad
        extendedSince = display.extendedSince
        absentSince = display.absentSince
        let hasRoad = display.hasRoad
        // hold 期間 extended 為真只維持 10m 縮放；多邊形
        // 與最近邊仍須當下有路才給，不拿舊路冒充即時。
        let extended = display.extended
        var s = RoadAhead.State()
        // 不精確一律 poorGPS（含沒查到路）：主畫面靠此
        // 狀態顯示降級膠囊，不可被 noRoad 吞掉假裝正常。
        s.onRoad = onRoad && hasRoad
        s.status = precise
            ? (s.onRoad ? "onRoad" : hasRoad ? "ok" : "noRoad")
            : "poorGPS"
        s.displayRangeM = extended
            ? RoadAhead.Parameters.displayRoadM
            : RoadAhead.Parameters.visionRangeM
        s.segments = extended && hasRoad && precise ? segs : []
        s.nearestRoadM = precise && hasRoad ? nearest : nil
        s.accuracyM = acc
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        s.updatedUptime = anchor
        s.statusText = hasRoad
            ? RoadAhead.distanceText(
                nearestM: nearest ?? 0, accuracyM: acc,
                headingAccuracyDeg: headingAcc, precise: precise,
                onRoad: s.onRoad)
            : (precise
                ? "前方車路：未提示不代表無路口"
                : "前方車路：定位/朝向誤差大，未提示不代表無路口")
        // 路寬來源欄位＋文案：最近段的來源誠實標示，
        // 推估（est_width/lanes/等級預設）不冒充實測。
        if hasRoad,
           let nearestSeg = segs.min(by: {
               $0.nearestM < $1.nearestM }) {
            s.widthSource = nearestSeg.widthSource.rawValue
            s.nearestWidthM = nearestSeg.widthM
            s.statusText += nearestSeg.widthSource.note
        }
        publish(s)
    }

    /// anchor 缺省為事件時刻（等待/失敗等純事件狀態，
    /// 無道路投影）；recompute 傳入最舊輸入錨點。
    private func emit(status: String, text: String,
                      accuracy: Double? = nil,
                      heading: Double? = nil,
                      headingAcc: Double? = nil,
                      anchor: TimeInterval? = nil) {
        var s = RoadAhead.State()
        s.status = status; s.statusText = text
        s.accuracyM = accuracy
        s.headingDeg = heading
        s.headingAccuracyDeg = headingAcc
        s.queryStatus = queryStatus
        s.updatedUptime = anchor ?? now
        publish(s, force: true)
    }
    /// 上失敗閂並立即縮回 6m；解閂條件見 recompute。
    private func latchFailure(status: String, text: String) {
        failureAt = now
        failureStatus = status; failureText = text
        extendedSince = nil; absentSince = nil
        isPreciseLatched = false; hasRoadLatched = false
        emit(status: status, text: text, anchor: failureAt)
    }
    private func flushPending() {
        guard let pendingState else { return }
        self.pendingState = nil
        // 補送保留原錨點不蓋新章：pending 的新鮮度自
        // 原輸入起算。已逾統一窗的 pending 直接丟棄，
        // 緊接的 recompute 會發正確的降級狀態，不把
        // 過期道路投影補送出去冒充即時。
        guard pendingState != state,
              now - pendingState.updatedUptime
                  <= RoadAhead.Parameters.freshnessWindowS
        else { return }
        lastEmitAt = now
        state = pendingState; onState?(pendingState)
    }
    private func publish(_ s: RoadAhead.State, force: Bool = false) {
        // 同錨點同內容重算（計時器拿舊輸入 recompute）
        // 不重發、不續命；pending 中間態已被本筆取代。
        if s == state { pendingState = nil; return }
        // 節流發布（朝向更新頻繁），狀態變化即時
        if !force, now - lastEmitAt < 0.2,
           s.displayRangeM == state.displayRangeM,
           s.status == state.status {
            // 節流不吞最後一筆：存 pending（含原錨點），
            // 計時器補送時保留原時間戳。
            pendingState = s; return
        }
        pendingState = nil
        lastEmitAt = now
        // 不重蓋章：updatedUptime 是輸入錨點，發布時刻
        // 只記 lastEmitAt 做節流，不進新鮮度計算。
        state = s
        onState?(s)
    }
}
