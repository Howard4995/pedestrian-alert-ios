import Foundation
import CoreGraphics
import CoreVideo
import CoreImage
import Compression
import Security
import VideoToolbox
import CoreMedia
import CoreMotion

/// 雲端高斯（v1.60 分工，Howard 確認）：以 H.264 視訊流
/// 上傳相機幀到雲端伺服器，收距離場柵格（proto2 另帶高度
/// 柵格，協定見 cloud-gaussian/server/protocol.py）。
/// 線格式維持既有契約：每幀 4-byte BE meta 長度 + JSON
/// meta（codec=h264）+ annexB（keyframe 帶 SPS/PPS）；
/// Jupyter/Kaggle 只在外層包 comm_msg buffers[0]，不改
/// 整包 bytes。不上傳 JPEG、不回退 JPEG。短 GOP／頻繁
/// IDR，連線、重連、解析度變更立即強制 IDR+SPS/PPS；
/// mailbox 只留最新幀。本地偵測只做行人識別；障礙物判斷
/// 交雲端高斯——距離場聚類後進警告決策（走廊距離/方向）。
/// 幀齡 >1500ms 不進警告；斷線/過期降級僅本地行人警告並
/// 誠實標示。預設關。
extension Notification.Name {
    /// v1.70 雲端新柵格到達（顯示鏈事件觸發，lock 外 post）
    static let cloudGridReceived =
        Notification.Name("cloudGridReceived")
}

final class CloudGaussianClient: NSObject, URLSessionWebSocketDelegate {
    static let shared = CloudGaussianClient()

    struct Snapshot {
        var enabled = false
        var connected = false
        var status = "雲端關閉"
        var recvFps: Double = 0
        var ageMs: Int? = nil
        // v1.91 二進位砍法：顯示柵格全程 raw Data，
        // 不再每幀 base64 編碼（舊 gridB64/heightB64）。
        // WKJSScriptingBuffer 為 iOS 27 API，部署目標
        // iOS 18 / CI Xcode 16.4 不可用；Metal 健康時
        // WebBridge 不送 JS 柵格，WebGL fallback 才在
        // 送出當下才 base64（見 WebBridge.pushSnapshot
        // 延遲編碼，v1.92 去重/strip 後才編）。
        // MetalRadar 直接讀 Data，不再 base64 解回。
        var gridData: Data? = nil    // 顯示柵格 raw bytes
        var heightData: Data? = nil  // proto2 高度柵格 raw
        var gridW = 100              // header grid_w，不寫死
        var gridH = 100              // header grid_h
        var cellM: Double = 0.1      // header cell_m
        var gridSeq: Int64 = 0       // JS 點雲快取鍵
        var synthetic = false
        var gridCleared = false      // 柵格已移除，JS 清快取
        var codec = "h264"           // v2.06 上行固定 H.264
        var upMbps: Double = 0       // v1.75 上行 Mbps（server 統計優先）
        var downMbps: Double = 0     // v1.75 下行 Mbps（server 統計優先）
        var serverNetAt: TimeInterval = 0 // server net_stats 時刻
        var latchReason: String? = nil // H.264 異常原因（短，不切 JPEG）
        // v2.18 空間記憶（CGM1，display-only）：與即時
        // gridData 分離，永不進警告/判綠。0=空，>0=信心。
        var memoryData: Data? = nil
        var memoryW = 0
        var memoryH = 0
        var memoryCellM: Double = 0.1
        var memorySeq: Int64 = 0
        var memoryVersion = 1  // CGM1 v1 前方 / v2 全向 / v3 全向+高度3D
        var memoryHeightData: Data? = nil
        var vioStatus: String? = nil
        /// config_ack 協商的 memory_v（4 = 伺服器會送
        /// pose 補幀；舊伺服器回 3 或不回）。補幀實際
        /// 以 pose 欄位是否到達為準，此欄供診斷對照。
        var negotiatedMemoryVersion = 0
        /// v2.39 LT-Mem（PROTOCOL_V3 §14/§15）：config_ack
        /// 回 person_boxes_v/wall_surface_v 才啟用；舊
        /// server 不回 = 0，全程不送人框、點狀渲染。
        var negotiatedPersonBoxesVersion = 0
        var negotiatedWallSurfaceVersion = 0
        /// CGM1 static mask 解壓後 bitmask（20000B，
        /// bit i=row*400+col，LSB first）；nil = 本幀
        /// 無有效 mask，退回點狀渲染。display-only。
        var memoryStaticMask: Data? = nil
    }

    private let lock = NSLock()
    private var snap = Snapshot()
    private var task: URLSessionWebSocketTask?
    // v1.74 目前連線身分（lock 保護）：handleResult 在 lock
    // 內比對，舊連線柵格不寫入新連線 snapshot；queue 內
    // 另以 task === 做權威檢查（control/send/receive）。
    private var currentTaskID: ObjectIdentifier?
    private var session: URLSession?
    private var seq: UInt64 = 0
    private var inFlight = 0         // queue 保護，WS 在途幀數
    private var submitBusy = false   // lock 保護，入口同步擋
    /// latest-frame-wins：編碼/信用窗忙碌時只保留最新一幀，
    /// 舊的 pending 直接丟棄，慢上行不排隊舊幀。
    private var latestSubmit: SubmitRequest?
    private var nextSlotUptime: TimeInterval = 0
    private var recvTimes: [TimeInterval] = []
    // v1.75 上下行量測（lock 保護，2 秒滑窗）
    private var txEvents: [(t: TimeInterval, bytes: Int)] = []
    private var rxEvents: [(t: TimeInterval, bytes: Int)] = []
    private func recordTx(_ bytes: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        txEvents.append((now, bytes))
        txEvents.removeAll { now - $0.t > 2 }
        lock.unlock()
    }
    private func recordRx(_ bytes: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        rxEvents.append((now, bytes))
        rxEvents.removeAll { now - $0.t > 2 }
        lock.unlock()
    }
    private var lastGridUptime: TimeInterval = 0
    // 警告用原始距離柵格（lock 保護）：與顯示柵格同源
    // 同幀，不另解碼。captureMs 為手機時鐘幀齡基準。
    private var warnGrid: Data? = nil
    private var warnHeight: Data? = nil
    // v1.70 警告柵格尺寸與顯示尺寸拆分：snap.gridH 改存
    // 裁切後顯示列數，警告必須讀全尺寸 warn 欄位，否則
    // count 斷言失敗、雲端警告整層消失。
    private var warnGridW = 0
    private var warnGridH = 0
    private var warnCellM = 0.1
    private var warnCaptureMs: Int64 = 0
    private var reconnectAt: TimeInterval = 0
    // Jupyter transport（adapter；原版 wss 並存）：serverURL
    // 含 "jupyter"（Kaggle proxy / VS Code Compatible URL，
    // https 或 wss）走 Jupyter comm 通道，幀與結果仍是原版
    // 整包 bytes（上行 buffers=[整包]、下行 buffers[0] 餵
    // handleResult、控制 dict 餵 handleControl），警告/雷達/
    // 解碼邏輯不改。以下欄位 queue 保護（receiveLoop 以捕獲
    // 的 commID 判別，不讀這些欄位）。URL 含 JWT，絕不 log。
    private var jupyterMode = false
    private var jupyterReady = false  // kernel ack ready 後才送幀/hello
    private var jupyterCommID: String?
    private var jupyterSessionID = ""
    private var jupyterConnecting = false  // GET kernels 中，防重入
    private var connectGeneration: UInt64 = 0  // disconnect 使 pending GET 失效
    // v1.96 重連錯誤分類/退避（queue 保護）：401/403
    // authBlocked 停重連等重貼 JWT；其餘失敗指數退避
    // 2→4→…→60 秒封頂，連線證據（ready/ack/柵格）歸零。
    private var reconnectBackoff: TimeInterval = 2
    private var authBlocked = false
    // 目前連線/pending GET 所屬 URL（trimmed，queue 保護，
    // 絕不 log/顯示）：改 URL 防抖到期時比對，決定是否
    // 主動 teardown 舊連線重連新位址。
    private var connectionURL = ""
    // comm_close/ready 逾時/watchdog 先記分類再 cancel，
    // receive-failure 統一 failConnection 讀取（綁 task
    // 身分，舊連線分類不污染新連線）。
    private var pendingFailure: (id: ObjectIdentifier,
                                 status: String,
                                 stopReconnect: Bool)?
    // v1.96 WS ping + inbound watchdog（queue 保護）：
    // 每 10 秒 sendPing，pong/任何 inbound 刷新
    // lastInboundAt；逾 30 秒無 inbound 判定半開連線切斷。
    private var pingWork: DispatchWorkItem?
    private var lastInboundAt: TimeInterval = 0
    // 改 URL 防抖（queue 保護）：逐字輸入不逐字斷線，
    // 停手 1 秒後 teardown 舊連線，下一幀連新位址。
    private var urlChangeWork: DispatchWorkItem?
    // Jupyter JWT URL Keychain 快取（lock 保護）：getter
    // 被 submit/watchdog 高頻呼叫，不逐次查 Keychain；
    // jupyterCacheLoaded 兼作舊設定遷移 once 旗標。
    private var cachedJupyterURL: String?
    private var jupyterCacheLoaded = false
    // v1.73 保持 30 幀（Howard）：信用窗 6->12（30fps x
    // 300ms 管線需 9 幀在途，窗 6 上限僅 20fps）；取消
    // 幀齡降 fps（基準幀齡 ~300ms 永遠跨不過 <120 恢復
    // 線，targetFps 被釘死 15）。acked=server 解碼 ack。
    private var sentSeq: UInt64 = 0
    private var ackedSeq: UInt64 = 0
    private var vtSession: VTCompressionSession?
    private var vtEncodeW = 0
    private var vtEncodeH = 0
    private var scaledPool: CVPixelBufferPool?
    private var needKeyframe = true
    private var encodeErrors = 0
    private var firstH264At: TimeInterval = 0
    private var lastAckAt: TimeInterval = 0
    private var lastSubmitUptime: TimeInterval = 0
    private var ageEMAms: Double = 0
    /// 短 GOP：6 幀（30fps 約 200ms）遠低於 1500ms
    /// warningMaxAgeMs，丟包後下一個 IDR 即可恢復。
    private static let maxKeyFrameInterval: Int = 6
    private static let maxKeyFrameIntervalDuration: Double = 0.25
    // v1.73 雲端幀數網頁熱更新可調（Howard）：設定頁滑桿
    // 經 settings 通道寫入並持久化，預設 30，範圍 10-30
    // （相機輸入 30 上限）。之後改預設/範圍只需熱更新
    // WebUI，不用重簽。幀齡不自動降速。
    var targetFps: Double {
        get {
            let v = UserDefaults.standard.double(
                forKey: "cloudFpsTarget")
            return v >= 10 && v <= 30 ? v : 30
        }
        set {
            let v = min(30, max(10, newValue.rounded()))
            UserDefaults.standard.set(v, forKey: "cloudFpsTarget")
            queue.async { [weak self] in
                if let vt = self?.vtSession {
                    VTSessionSetProperty(vt,
                        key: kVTCompressionPropertyKey_ExpectedFrameRate,
                        value: v as CFNumber)
                }
            }
        }
    }
    private var submitBusySince: TimeInterval = 0
    var uplinkCodec: String {
        get { "h264" }
        set { UserDefaults.standard.set("h264",
                                        forKey: "cloudUplinkCodec") }
    }
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "cloud-gaussian",
                                      qos: .userInitiated)
    // v2.18 IMU 上行：raw accel（含重力）+raw gyro 100Hz，
    // 50ms 批次。只在 server config_ack 明示 imu=true 後
    // 送（舊 server 未知 text 會誤認 pending_meta，硬門檻）。
    private let imuMotion = CMMotionManager()
    private let imuQueue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated; return q
    }()
    private var imuAccepted = false // queue 保護
    private var imuRunning = false // queue 保護
    private var imuBatch: [[Double]] = [] // queue 保護
    private var imuGyroBatch: [[Double]] = [] // queue 保護
    private var lastMemoryUptime: TimeInterval = 0 // lock 保護
    /// v2.39 最近一次完成偵測的人框快取（lock 保護）：
    /// handleFrame 先送雲端幀、後跑 detectBatch（20fps），
    /// 人框無法搭同幀；改附到後續幀 meta 並帶偵測幀
    /// capture mono ns，永不等框延遲送幀。nil = 尚無
    /// 完成偵測（欄位省略）；空陣列 = 偵測完成、無人。
    private var cachedPersonBoxes: [[Double]]? = nil
    private var cachedPersonBoxesMonoNs: Int64 = 0
    /// 空間記憶顯示補幀（lock 保護，v2.37）：CGM1 10Hz
    /// 兩包間以既有 100Hz 陀螺儀積分轉角，Metal 記憶層
    /// 繞原點旋轉整層幽靈。只動顯示，不進警告／判綠。
    private var memoryYaw = MemoryYawCompensator()
    /// 世界向上在裝置系的單位向量（queue 保護）：由既有
    /// 100Hz 原始加速度低通估計，供陀螺儀投影 ω·up。
    private var memoryUpVector: (x: Double, y: Double, z: Double)?
    var memoryEnabled: Bool {
        get {
            UserDefaults.standard.object(
                forKey: "cloudMemoryEnabled") as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue,
                                      forKey: "cloudMemoryEnabled")
            if !newValue {
                queue.async { [weak self] in
                    self?.stopIMU(clearAccepted: false) }
                lock.lock()
                clearMemoryDisplayLocked()
                lock.unlock()
            } else {
                queue.async { [weak self] in
                    self?.startIMUIfNeeded() }
            }
        }
    }

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "cloudGaussianEnabled") }
        set {
            UserDefaults.standard.set(newValue,
                                      forKey: "cloudGaussianEnabled")
            if !newValue {
                disconnect(status: "雲端關閉")
            } else {
                // 手動重新開啟＝明確重試：清 401/403 停重連
                // 與退避，不必改 URL 也能再試一次。
                queue.async { [weak self] in
                    self?.authBlocked = false
                    self?.reconnectBackoff = 2
                    self?.reconnectAt = 0
                }
            }
        }
    }
    /// 共用欄位分流儲存（v1.96）：Jupyter JWT URL 只存
    /// Keychain（等同 kernel 執行權，不進 UserDefaults
    /// 明文、不 log、不進 WebView payload）；原版 wss URL
    /// 行為不變，仍存 UserDefaults cloudGaussianURL。
    /// 單一欄位語意不變：寫入新值取代舊值（換模式即清
    /// 另一邊），清空即兩邊都清。舊版（v1.94/95）已存
    /// UserDefaults 的 Jupyter URL 首次讀取自動遷移
    /// Keychain 並抹除明文，不遺失設定。
    var serverURL: String {
        get {
            migrateLegacyJupyterURLIfNeeded()
            lock.lock()
            let cached = cachedJupyterURL
            lock.unlock()
            if let cached, !cached.isEmpty { return cached }
            return UserDefaults.standard.string(
                forKey: "cloudGaussianURL") ?? ""
        }
        set {
            let old = serverURL
            let defaults = UserDefaults.standard
            if Self.looksLikeJupyterSecret(newValue) {
                if Self.keychainWrite(newValue) {
                    defaults.removeObject(
                        forKey: "cloudGaussianURL")
                } else {
                    // Keychain 寫入失敗：絕不退回明文
                    // UserDefaults，只留記憶體快取本次
                    // 執行有效並明示（重啟需重貼）。
                    defaults.removeObject(
                        forKey: "cloudGaussianURL")
                    setStatus("Jupyter URL 存入 Keychain 失敗，僅本次執行有效（本地）",
                              connected: false)
                }
                defaults.set(true, forKey:
                    "cloudGaussianURLIsJupyter")
                setCachedJupyterURL(newValue)
            } else if newValue.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty {
                _ = Self.keychainWrite(nil)
                defaults.removeObject(forKey: "cloudGaussianURL")
                defaults.set(false, forKey:
                    "cloudGaussianURLIsJupyter")
                setCachedJupyterURL(nil)
            } else {
                defaults.set(newValue,
                             forKey: "cloudGaussianURL")
                _ = Self.keychainWrite(nil)
                defaults.set(false, forKey:
                    "cloudGaussianURLIsJupyter")
                setCachedJupyterURL(nil)
            }
            if old != newValue {
                scheduleURLChangeReconnect()
            }
        }
    }

    /// 含 "jupyter" 或 JWT 形狀即視為機密 URL：逐字
    /// 輸入/貼上途中也走 Keychain，不讓 JWT 片段落入
    /// UserDefaults 明文。eyJ 只認段首（/ . = 之後或
    /// 字串開頭，v1.97）：任意位置含 eyJ 的一般 wss
    /// URL 不誤判遮罩/Keychain。transport 判定仍只認
    /// isJupyterURL（https/wss），兩者分工不同。
    static func looksLikeJupyterSecret(_ raw: String) -> Bool {
        if raw.lowercased().contains("jupyter") {
            return true
        }
        let s = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return s.hasPrefix("eyJ") || s.contains("/eyJ")
            || s.contains(".eyJ") || s.contains("=eyJ")
    }

    private func setCachedJupyterURL(_ value: String?) {
        lock.lock()
        cachedJupyterURL = value
        jupyterCacheLoaded = true
        lock.unlock()
    }

    /// 舊設定遷移（once，lock 內）：UserDefaults 內已有
    /// Jupyter JWT URL（v1.94/95 共用欄位明文）→ 移入
    /// Keychain 成功才抹除明文；Keychain 失敗保留明文
    /// 不遺失、下次啟動重試遷移，本次以快取供連線。
    /// 無舊 Jupyter 值時依旗標載入 Keychain 快取；
    /// 原版 wss 設定完全不動。
    private func migrateLegacyJupyterURLIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !jupyterCacheLoaded else { return }
        jupyterCacheLoaded = true
        let defaults = UserDefaults.standard
        if let legacy = defaults.string(
                forKey: "cloudGaussianURL"),
           Self.looksLikeJupyterSecret(legacy),
           !legacy.trimmingCharacters(
               in: .whitespacesAndNewlines).isEmpty {
            if Self.keychainWrite(legacy) {
                defaults.removeObject(
                    forKey: "cloudGaussianURL")
            }
            defaults.set(true, forKey:
                "cloudGaussianURLIsJupyter")
            cachedJupyterURL = legacy
            return
        }
        if defaults.bool(forKey: "cloudGaussianURLIsJupyter") {
            cachedJupyterURL = Self.keychainRead()
        }
    }

    // MARK: Keychain（Jupyter JWT URL 專用）
    private static let keychainService =
        "com.howard.pedestrian.cloud"
    private static let keychainAccount = "jupyterProxyURL"

    private static func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount,
         kSecAttrSynchronizable as String: false]
    }

    private static func keychainRead() -> String? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary,
                                  &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    /// nil/空字串＝刪除。回傳是否成功；失敗由呼叫端
    /// 明示，絕不靜默退回明文儲存。
    @discardableResult
    private static func keychainWrite(_ value: String?) -> Bool {
        let query = keychainQuery()
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess
                || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            return false
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil)
            == errSecSuccess
    }

    /// 改 URL 主動斷線重連（v1.96）：逐字輸入防抖 1 秒，
    /// 停手後若現有連線/pending GET 屬於舊位址即
    /// teardown，下一幀 submit 以新位址重連；新位址的
    /// 連線已先建立（無舊連線時 submit 立即連）則不誤殺。
    /// 清 401/403 停重連與退避延到防抖到期執行時
    /// （v1.97）：排程當下先清，防抖 1 秒內舊連線
    /// 401/403 會重設 authBlocked 且到期不再清，新
    /// URL 永遠不重連；到期才清給新 JWT 乾淨第一次
    /// 機會。queue 內排程。
    private func scheduleURLChangeReconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.urlChangeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.urlChangeWork = nil
                self.authBlocked = false
                self.reconnectBackoff = 2
                self.reconnectAt = 0
                let current = self.serverURL
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                if self.connectionURL == current,
                   self.task != nil || self.jupyterConnecting {
                    return
                }
                guard self.task != nil
                        || self.jupyterConnecting else {
                    if self.enabled {
                        self.setStatus(
                            "雲端網址已變更，連線中…",
                            connected: false)
                    }
                    return
                }
                self.teardownConnection(
                    status: self.enabled
                        ? "雲端網址已變更，重新連線中…"
                        : "雲端關閉")
            }
            self.urlChangeWork = work
            self.queue.asyncAfter(deadline: .now() + 1.0,
                                  execute: work)
        }
    }
    /// 雲端深度模型（A/B 切換，Howard 自用非商業）：
    /// "da3"（DA3Metric-Large，Apache-2.0）或
    /// "depthpro2"（Apple DepthPro2，apple-amlr 非商業）。
    /// 逐幀 meta 送伺服器，雙模型常駐即時切換免重連。
    var depthModel: String {
        get {
            let v = UserDefaults.standard.string(
                forKey: "cloudDepthModel") ?? "da3"
            return v == "depthpro2" ? "depthpro2" : "da3"
        }
        set {
            UserDefaults.standard.set(
                newValue == "depthpro2" ? "depthpro2" : "da3",
                forKey: "cloudDepthModel")
        }
    }
    /// v1.75 深連結自動填 URL/token（Howard）：
    /// pedestrian://cloud?url=<wss...>&token=<...>
    /// 只收 wss（iOS 擋明文 ws），token 8-128 字元；
    /// 填入並開啟雲端、斷舊連線重連。回傳是否套用。
    @discardableResult
    func applyDeepLink(_ link: URL) -> Bool {
        guard link.scheme == "pedestrian",
              let comps = URLComponents(url: link,
                  resolvingAgainstBaseURL: false),
              let items = comps.queryItems else { return false }
        func q(_ names: [String]) -> String? {
            items.first { names.contains($0.name) }?.value
        }
        guard let rawURL = q(["url", "server"]),
              let srv = URL(string: rawURL),
              srv.scheme == "wss", srv.host != nil,
              let tok = q(["token"]),
              tok.count >= 8, tok.count <= 128,
              !tok.contains(where: { $0.isWhitespace })
        else { return false }
        serverURL = rawURL
        token = tok
        disconnect(status: "雲端設定已更新")
        enabled = true
        setStatus("雲端設定已填入，連線中…", connected: false)
        return true
    }
    var token: String {
        get { UserDefaults.standard.string(
                forKey: "cloudGaussianToken") ?? "" }
        set { UserDefaults.standard.set(
                newValue, forKey: "cloudGaussianToken") }
    }

    /// 雲端健康：已開啟、已連線、且最近一張距離場
    /// 在 1500ms 內到達（Howard 定案）。本地深度停跑只認這個狀態；
    /// 斷線/無新資料超過 1500ms 即不健康，本地深度
    /// 下一幀自動恢復（不補幀、不假裝雲端還在）。
    var isHealthy: Bool {
        guard enabled else { return false }
        lock.lock(); defer { lock.unlock() }
        return snap.connected && warnGrid != nil
            && !snap.synthetic
            && ProcessInfo.processInfo.systemUptime
                - lastGridUptime <= 1.5
    }

    /// 雲端障礙（距離場聚類結果）：dist=最近緣前向公尺，
    /// lat=橫向中心（左負右正），halfWidth=橫向半寬。
    struct CloudObstacle {
        var dist: Double
        var lat: Double
        var halfWidth: Double
        var cellCount: Int
        var p90HeightM: Double = 0 // v1.69 高度感知
        var lowOnly: Bool = false
        /// v2.38 藍帶內近緣距離：只算格中心落在藍帶
        /// [-corridorHalfWidthM, +corridorHalfWidthM]
        /// （±0.3m，與雷達藍帶同寬單一真相）的佔據格；
        /// nil = 無藍帶格 = 非阻擋（側邊，只顯示）。
        var pathDist: Double? = nil
        var blocking: Bool { pathDist != nil }
    }

    /// 警告幀齡門檻：>1500ms（Howard 定案，雲端往返延遲） 距離場不進警告（步行 1.4m/s
    /// 已移動約 0.5m，舊位置不可當現在）。顯示層 stale
    /// 門檻 800ms 不變，兩者分開誠實標示。
    static let warningMaxAgeMs = 1500

    /// 雲端警告狀態：active=已開啟、連線、且最新距離場
    /// 幀齡 ≤1500ms。publish 降級文案與 processFrame 注入
    /// 障礙共用此判定，不各算各的。
    func warningStatus() -> (enabled: Bool, active: Bool,
                              ageMs: Int?) {
        guard enabled else { return (false, false, nil) }
        lock.lock(); defer { lock.unlock() }
        guard snap.connected, warnGrid != nil, !snap.synthetic else {
            return (true, false, nil)
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let age = Int(max(0, nowMs - warnCaptureMs))
        return (true, age <= Self.warningMaxAgeMs, age)
    }

    /// 距離場 → 障礙聚類（4-鄰接連通域）。範圍：前向
    /// 0.15–5m（雷達視角 5m）、橫向 ±1.2m（走廊 ±0.3
    /// 加兩側閃避車道）。距離碼 0=未知/無回波，不是暢通，
    /// 只聚佔據格、不由未知推論安全。最小面積濾噪：
    /// 0.02m²（cell 0.05→8 格、0.1→3 格）。
    /// 非 active 回空清單，呼叫端誠實降級，不假裝雲端在。
    func warningObstacles() -> [CloudObstacle] {
        let _perf = PerfSignpost.start("cloudCluster")
        defer { PerfSignpost.stop("cloudCluster", _perf) }
        let status = warningStatus()
        guard status.active else { return [] }
        lock.lock()
        let grid = warnGrid
        let heightGrid = warnHeight
        let gw = warnGridW, gh = warnGridH
        let cell = warnCellM
        lock.unlock()
        guard let grid, gw > 0, gh > 0,
              grid.count == gw * gh,
              cell >= 0.01, cell <= 1.0 else { return [] }
        let xMin = -Double(gw) * cell / 2
        let yMax = Double(gh) * cell
        func xOf(_ c: Int) -> Double {
            xMin + (Double(c) + 0.5) * cell
        }
        func yOf(_ r: Int) -> Double {
            yMax - (Double(r) + 0.5) * cell
        }
        // 只掃警告範圍（前向 ≤5m、橫向 ±1.2m，約 1/8 格），
        // 不全柵格逐格算座標，30fps 聚類不吃 CPU。
        var occupied = [Bool](repeating: false, count: gw * gh)
        let rLo = max(0, Int(((yMax - 5.0) / cell).rounded(.down)))
        let rHi = min(gh - 1,
                      Int(((yMax - 0.15) / cell).rounded(.up)))
        let cLo = max(0, Int(((-1.2 - xMin) / cell).rounded(.down)))
        let cHi = min(gw - 1,
                      Int(((1.2 - xMin) / cell).rounded(.up)))
        if rLo <= rHi, cLo <= cHi {
            for r in rLo...rHi {
                let y = yOf(r)
                if y < 0.15 || y > 5.0 { continue }
                for c in cLo...cHi where abs(xOf(c)) <= 1.2 {
                    if grid[r * gw + c] != 0 {
                        occupied[r * gw + c] = true
                    }
                }
            }
        }
        let minCells = max(3, Int((0.015 / (cell * cell)).rounded()))
        var visited = [Bool](repeating: false, count: gw * gh)
        var out: [CloudObstacle] = []
        for start in 0..<(gw * gh) where occupied[start]
            && !visited[start] {
            var stack = [start]
            visited[start] = true
            var count = 0
            var cells: [(Int,Int)] = []
            var heights: [Double] = []
            var minY = Double.greatestFiniteMagnitude
            var sumX = 0.0
            var loX = Double.greatestFiniteMagnitude
            var hiX = -Double.greatestFiniteMagnitude
            while let idx = stack.popLast() {
                let r = idx / gw, c = idx % gw
                count += 1
                cells.append((r,c))
                if let heightGrid, heightGrid[idx] > 0 {
                    heights.append(Double(heightGrid[idx]) * 0.02)
                }
                minY = min(minY, yOf(r))
                let x = xOf(c)
                sumX += x
                loX = min(loX, x); hiX = max(hiX, x)
                for (dr, dc) in [(-1,0),(1,0),(0,-1),(0,1)] { // v1.69 4-鄰接
                    let nr = r + dr, nc = c + dc
                    guard nr >= 0, nr < gh, nc >= 0, nc < gw
                    else { continue }
                    let nIdx = nr * gw + nc
                    if occupied[nIdx], !visited[nIdx] {
                        visited[nIdx] = true
                        stack.append(nIdx)
                    }
                }
            }
            guard count >= minCells else { continue }
            // v1.69 侵蝕核心抵銷 splat 3x3：core=4鄰居全佔據
            let cellSet = Set(cells.map { $0.0 * gw + $0.1 })
            var core: [(Int,Int)] = []
            for (r,c) in cells {
                if cellSet.contains((r-1)*gw+c), cellSet.contains((r+1)*gw+c),
                   cellSet.contains(r*gw+c-1), cellSet.contains(r*gw+c+1) {
                    core.append((r,c))
                }
            }
            guard core.count >= 2 else { continue }
            // 穩健近緣：[y,y+0.15] 帶內 core>=2 的最小 y
            var robustY = minY
            let coreYs = core.map { yOf($0.0) }.sorted()
            for y in coreYs where coreYs.filter({ $0 >= y && $0 <= y + 0.15 }).count >= 2 {
                robustY = y; break
            }
            // v2.38 pathDist：只取侵蝕 core 格（與
            // robustY 同源，抵銷 splat 3x3）中格中心
            // 落在藍帶 [-corridorHalfWidthM,
            // +corridorHalfWidthM] 內者，穩健近緣同
            // robustY 口徑（[y,y+0.15] 帶內 ≥2 core 格
            // 的最小 y）。藍帶 core 格 <2、或無此穩健
            // 窗（稀疏斜入）視為非阻擋，不以原始格/
            // 單格近緣繞過穩健判定警告。
            let bandHalf = GroundGeometry.corridorHalfWidthM
            let bandYs = core
                .filter { abs(xOf($0.1)) <= bandHalf }
                .map { yOf($0.0) }.sorted()
            var pathDist: Double? = nil
            if bandYs.count >= 2 {
                pathDist = bandYs.first { y in
                    bandYs.filter {
                        $0 >= y && $0 <= y + 0.15
                    }.count >= 2
                }
            }
            heights.sort()
            let p90 = heights.isEmpty ? 0
                : heights[min(heights.count-1, Int(Double(heights.count)*0.9))]
            let widthM = (hiX - loX) + cell
            let depthM = (cells.map{yOf($0.0)}.max() ?? minY) - minY
            // 地板片否決：寬觸兩緣+縱深大+低 => 不當牆
            if widthM >= 2.0, depthM >= 1.0, p90 < 0.36, !heights.isEmpty { continue }
            out.append(CloudObstacle(
                dist: robustY,
                lat: (loX + hiX) / 2,  // bbox 中點，區間=真實佔據
                halfWidth: (hiX - loX) / 2 + cell / 2,
                cellCount: count, p90HeightM: p90,
                lowOnly: !heights.isEmpty && p90 < 0.24,
                pathDist: pathDist))
        }
        // v2.38 排序：阻擋藍帶者以 pathDist 升冪在前
        // （警告目標不被側邊近塊擠出上限 8），非阻擋
        // 以 dist 升冪在後供顯示/車道淨空。移除舊
        // ±0.35 放寬走廊優先判定。
        return Array(out.sorted { a, b in
            if a.blocking != b.blocking { return a.blocking }
            return (a.pathDist ?? a.dist)
                < (b.pathDist ?? b.dist)
        }.prefix(8))
    }

    /// v1.70 顯示鏈廉價檢查：目前可顯示柵格 seq（無柵格 nil），
    /// 只上鎖讀兩欄，不組 snapshot。
    func displayGridSeq() -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return snap.gridData == nil ? nil : snap.gridSeq
    }

    /// 走路雷達顯示用：只拷顯示柵格／記憶，不算網速、不改
    /// snap。過期規則與 snapshot() 相同，過期欄位在回傳值
    /// 清空，不把舊圖冒充新鮮。
    struct DisplaySnapshot {
        var gridData: Data?
        var heightData: Data?
        var gridW: Int
        var gridH: Int
        var cellM: Double
        var gridSeq: Int64
        var memoryData: Data?
        var memoryHeightData: Data?
        var memoryW: Int
        var memoryH: Int
        var memoryCellM: Double
        var memoryVersion: Int
        var memorySeq: Int64
        var memoryStaticMask: Data?
    }

    func displaySnapshot() -> DisplaySnapshot {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        var grid = snap.gridData
        var height = snap.heightData
        if grid != nil, now - lastGridUptime > 0.8 {
            grid = nil
            height = nil
        }
        var memory = snap.memoryData
        var memoryHeight = snap.memoryHeightData
        var memoryStaticMask = snap.memoryStaticMask
        if memory != nil,
           now - lastMemoryUptime > 2.0 || !memoryEnabled {
            memory = nil
            memoryHeight = nil
            memoryStaticMask = nil
            memoryYaw.reset()
        }
        return DisplaySnapshot(
            gridData: grid, heightData: height,
            gridW: snap.gridW, gridH: snap.gridH,
            cellM: snap.cellM, gridSeq: snap.gridSeq,
            memoryData: memory, memoryHeightData: memoryHeight,
            memoryW: snap.memoryW, memoryH: snap.memoryH,
            memoryCellM: snap.memoryCellM,
            memoryVersion: snap.memoryVersion,
            memorySeq: snap.memorySeq,
            memoryStaticMask: memoryStaticMask)
    }

    /// Metal 點雲每幀只讀識別欄：seq／尺寸／是否仍新鮮。
    /// 柵格本體只在識別變化時再 displaySnapshot()。
    func displayGridStamp() -> (seq: Int64, live: Bool,
                                w: Int, h: Int, cell: Double) {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let live = snap.gridData != nil && now - lastGridUptime <= 0.8
        return (snap.gridSeq, live, snap.gridW, snap.gridH, snap.cellM)
    }

    /// Metal 記憶層每幀識別欄 + 補幀變換（顯示 only）。
    struct DisplayMemoryStamp {
        var seq: Int64
        var live: Bool
        var w: Int
        var h: Int
        var cell: Double
        var version: Int
        /// fallback 陀螺儀補幀 RotY 角度（-積分轉角）。
        var yawRotationRad: Double
        /// 距上一包 CGM1 到達秒數（平移 dt／凍結用）。
        var ageSec: Double
        /// pose 主路徑變換：矩陣 = 相機MVP ×
        /// RotY(poseRotationRad) × T(poseTransX,0,poseTransZ)。
        /// nil = 無 pose／速度無效，走 fallback。
        var poseRotationRad: Double?
        var poseTransX: Double
        var poseTransZ: Double
    }

    /// Metal 記憶層每幀只讀識別欄；柵格只在 seq／過期變化時拷。
    /// 補幀變換在此以當下 age 算好（150ms 凍結在
    /// compensator 內），過期／關閉回零變換。
    func displayMemoryStamp() -> DisplayMemoryStamp {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        let live = snap.memoryData != nil
            && snap.memoryW > 0 && snap.memoryH > 0
            && now - lastMemoryUptime <= 2.0 && memoryEnabled
        let age = live ? max(0, now - lastMemoryUptime) : 0
        let poseT = live
            ? memoryYaw.poseTransform(elapsedSec: age) : nil
        return DisplayMemoryStamp(
            seq: snap.memorySeq, live: live,
            w: snap.memoryW, h: snap.memoryH,
            cell: snap.memoryCellM, version: snap.memoryVersion,
            yawRotationRad: live
                ? memoryYaw.displayRotationRad : 0,
            ageSec: age,
            poseRotationRad: poseT?.rotationRad,
            poseTransX: poseT?.transX ?? 0,
            poseTransZ: poseT?.transZ ?? 0)
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var s = snap
        s.enabled = enabled
        let now = ProcessInfo.processInfo.systemUptime
        recvTimes.removeAll { now - $0 > 2 }
        txEvents.removeAll { now - $0.t > 2 }
        rxEvents.removeAll { now - $0.t > 2 }
        if now - s.serverNetAt > 3 {
            // server 統計過期才退回手機端量測
            s.upMbps = Double(txEvents.reduce(0) { $0 + $1.bytes })
                * 8 / 2 / 1_000_000
            s.downMbps = Double(rxEvents.reduce(0) { $0 + $1.bytes })
                * 8 / 2 / 1_000_000
        }
        s.recvFps = recvTimes.count >= 2
            ? Double(recvTimes.count - 1) /
              max(0.001, (recvTimes.last ?? now) - (recvTimes.first ?? now))
            : 0
        if warnGrid != nil { // v1.69 幀齡即時老化，不凍結
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            s.ageMs = Int(max(0, nowMs - warnCaptureMs))
        }
        if s.memoryData != nil,
           now - lastMemoryUptime > 2.0 || !memoryEnabled {
            s.memoryData = nil // 記憶過期/關閉即撤，不凍結
            s.memoryHeightData = nil
            memoryYaw.reset()
        }
        if s.gridData != nil, now - lastGridUptime > 0.8 {
            s.gridData = nil           // stale 移除，不冒充新鮮
            s.heightData = nil
            s.ageMs = nil
            if s.connected { s.status = "雲端無新資料（本地）" }
        }
        snap = s
        return s
    }

    private func setStatus(_ text: String, connected: Bool? = nil) {
        lock.lock()
        snap.status = text
        if let connected { snap.connected = connected }
        lock.unlock()
    }

    // 每條新連線/disconnect/send-error/receive-failure
    // 都重置 H.264 狀態：下一幀強制 IDR+SPS/PPS。
    // queue 內呼叫。
    private func resetH264RetryState() {
        encodeErrors = 0
        firstH264At = 0
        lastAckAt = 0
        needKeyframe = true
        lock.lock()
        snap.latchReason = nil
        snap.codec = "h264"
        lock.unlock()
    }

    /// VT session 統一失效：disconnect／send-error／
    /// receive-failure／新連線／解析度變更都走這裡；
    /// 縮放 pool 一併丟棄重建。queue 內呼叫。
    private func invalidateVTSession() {
        if let vt = vtSession {
            VTCompressionSessionInvalidate(vt)
            vtSession = nil
        }
        vtEncodeW = 0
        vtEncodeH = 0
        scaledPool = nil
        needKeyframe = true
    }

    /// H.264 異常只誠實標示並強制下一幀 IDR，絕不改送
    /// JPEG。缺雲端資料不得當成安全。queue 內呼叫。
    private func noteH264Problem(reason: String, status: String) {
        needKeyframe = true
        lock.lock()
        snap.latchReason = reason
        snap.codec = "h264"
        lock.unlock()
        setStatus(status)
    }

    private func clearH264Problem(status: String?) {
        encodeErrors = 0
        firstH264At = 0
        lastAckAt = ProcessInfo.processInfo.systemUptime
        lock.lock()
        snap.latchReason = nil
        snap.codec = "h264"
        lock.unlock()
        if let status { setStatus(status) }
    }

    /// 釋放 mailbox；若期間有更新幀，立刻改送最新幀。
    /// queue 內呼叫。
    private func releaseSubmitAndDrainLatest() {
        lock.lock()
        let next = latestSubmit
        latestSubmit = nil
        if next == nil {
            submitBusy = false
            lock.unlock()
            return
        }
        submitBusySince = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        processSubmit(next!)
    }

    /// task 指派統一入口（queue 內呼叫）：同步 lock 保護
    /// 的 currentTaskID，供 lock 內身分檢查原子比對。
    private func setCurrentTask(_ t: URLSessionWebSocketTask?) {
        task = t
        lock.lock()
        currentTaskID = t.map(ObjectIdentifier.init)
        lock.unlock()
    }

    private func disconnect(status: String) {
        queue.async { [weak self] in
            guard let self else { return }
            // 明確 disconnect（關閉/深連結）取消改 URL
            // 防抖，避免 1 秒後誤殺剛建立的新連線。
            self.urlChangeWork?.cancel()
            self.urlChangeWork = nil
            self.teardownConnection(status: status)
        }
    }

    /// 連線狀態統一清除（queue 內）：Jupyter pending GET
    /// 一併失效不在關閉後又自己連上；ping watchdog 停；
    /// latch/VT/信用/keyframe 重置與舊版 disconnect 同。
    /// 不碰 status/reconnectAt，由呼叫端分類決定。
    private func clearConnectionState() {
        connectGeneration &+= 1
        jupyterConnecting = false
        jupyterMode = false
        jupyterReady = false
        jupyterCommID = nil
        pingWork?.cancel()
        pingWork = nil
        pendingFailure = nil
        connectionURL = ""
        setCurrentTask(nil)
        inFlight = 0
        ackedSeq = sentSeq
        needKeyframe = true
        resetH264RetryState()
        invalidateVTSession()
        nextSlotUptime = 0
        stopIMU()
        lock.lock()
        snap.negotiatedPersonBoxesVersion = 0
        snap.negotiatedWallSurfaceVersion = 0
        cachedPersonBoxes = nil
        clearMemoryDisplayLocked()
        lock.unlock()
    }

    /// 呼叫端須已持有 lock。記憶畫面與補幀狀態一起清掉。
    private func clearMemoryDisplayLocked() {
        snap.memoryData = nil
        snap.memoryHeightData = nil
        snap.memoryStaticMask = nil
        memoryYaw.reset()
    }

    /// 主動 teardown（queue 內）：改 URL/關閉/深連結。
    private func teardownConnection(status: String) {
        task?.cancel(with: .goingAway, reason: nil)
        clearConnectionState()
        setStatus(status, connected: false)
    }

    /// 失敗後排程（queue 內）：401/403 停重連等重貼
    /// JWT（authBlocked，改 URL/重新開啟才清）；其餘
    /// 指數退避 2→4→…→60 秒封頂，取代固定 2 秒。
    private func scheduleReconnectOrStop(status: String,
                                         stop: Bool) {
        if stop {
            authBlocked = true
            setStatus(status
                + "；已停止重連，請重貼新 Jupyter URL",
                connected: false)
            return
        }
        let delay = reconnectBackoff
        reconnectAt = ProcessInfo.processInfo.systemUptime
            + delay
        reconnectBackoff = min(60, delay * 2)
        setStatus(status + "（\(Int(delay))秒後重連）",
                  connected: false)
    }

    /// WS 連線失敗統一分類（queue 內，receive-failure/
    /// send-error/watchdog 共用）：HTTP upgrade 狀態優先
    /// （401/403 認證失效停重連、404 kernel 死），其次
    /// pendingFailure 分類（comm_close/ready 逾時 adapter
    /// 未就緒、watchdog 半開），其餘一般斷線退避重連。
    /// 狀態文案永遠不含 URL/JWT/error 原文。
    private func failConnection(
            _ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        let httpCode = (t.response as? HTTPURLResponse)?
            .statusCode
        var status: String?
        var stop = false
        if let pendingFailure,
           pendingFailure.id == ObjectIdentifier(t) {
            status = pendingFailure.status
            stop = pendingFailure.stopReconnect
        }
        if httpCode == 401 || httpCode == 403 {
            status = "雲端認證失敗（HTTP \(httpCode!)）：JWT 可能已失效（本地）"
            stop = true
        } else if httpCode == 404 {
            status = "雲端 kernel 不存在或已結束（HTTP 404），請確認 session 仍在執行（本地）"
            stop = false
        } else if status == nil {
            status = httpCode.map {
                "雲端斷線（HTTP \($0)，本地）"
            } ?? "雲端斷線（本地）"
        }
        t.cancel(with: .abnormalClosure, reason: nil)
        clearConnectionState()
        scheduleReconnectOrStop(status: status!, stop: stop)
    }

    /// GET /api/kernels 失敗分類（queue 內）：與 WS
    /// upgrade 同口徑（401/403 停、404 kernel 死、
    /// 200 無 kernel＝session 已結束），其餘退避重連。
    private func failJupyterKernelsRequest(
            statusCode: Int?, kernelFound: Bool) {
        connectionURL = ""
        switch statusCode {
        case 401, 403:
            scheduleReconnectOrStop(
                status: "雲端認證失敗（HTTP \(statusCode!)）：JWT 可能已失效（本地）",
                stop: true)
        case 404:
            scheduleReconnectOrStop(
                status: "雲端 kernel 不存在或已結束（HTTP 404），請確認 session 仍在執行（本地）",
                stop: false)
        case 200 where !kernelFound:
            scheduleReconnectOrStop(
                status: "找不到 kernel（session 可能已結束），請確認 Kaggle session 仍在執行（本地）",
                stop: false)
        case .some(let code):
            scheduleReconnectOrStop(
                status: "雲端連線失敗（HTTP \(code)，本地）",
                stop: false)
        case nil:
            scheduleReconnectOrStop(
                status: "雲端連線失敗（本地）", stop: false)
        }
    }

    /// 連線證據（ready/ack/柵格，queue 內）：退避歸零、
    /// 清停重連，之後的偶發斷線從 2 秒重新退避。
    private func noteConnectionAlive() {
        reconnectBackoff = 2
        authBlocked = false
        lastInboundAt = ProcessInfo.processInfo.systemUptime
    }

    // MARK: WS ping + inbound watchdog（v1.96）

    /// 每條新 task 啟動（queue 內，兩種 transport 共用）：
    /// 10 秒一 ping，pong 或任何 inbound 刷新
    /// lastInboundAt；逾 30 秒無 inbound 判定半開連線
    /// （NAT/代理默默丟棄、receive 永不回來）主動切斷
    /// 走分類退避重連，不無限卡「連線」假活。
    private func startPingWatchdog(
            _ t: URLSessionWebSocketTask) {
        pingWork?.cancel()
        lastInboundAt = ProcessInfo.processInfo.systemUptime
        schedulePing(t, after: 10)
    }

    private func schedulePing(_ t: URLSessionWebSocketTask,
                              after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.pingTick(t)
        }
        pingWork = work
        queue.asyncAfter(deadline: .now() + delay,
                         execute: work)
    }

    private func pingTick(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastInboundAt > 30 {
            pendingFailure = (
                id: ObjectIdentifier(t),
                status: "雲端連線逾時無回應（半開連線已切斷，本地）",
                stopReconnect: false)
            failConnection(t)
            return
        }
        t.sendPing { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.task === t else { return }
                if error != nil {
                    self.pendingFailure = (
                        id: ObjectIdentifier(t),
                        status: "雲端 ping 失敗（連線已失效，本地）",
                        stopReconnect: false)
                    self.failConnection(t)
                } else {
                    self.lastInboundAt = ProcessInfo
                        .processInfo.systemUptime
                }
            }
        }
        // ping completion 可能永不回來（半開）：下一 tick
        // 照常排，watchdog 以 lastInboundAt 判定切斷。
        schedulePing(t, after: 10)
    }

    private func ensureConnected() {
        guard enabled else { return }
        if task != nil { return }
        // 401/403 已停重連：保留分類文案，不逐幀覆寫，
        // 等改 URL 或重新開啟雲端才再試。
        guard !authBlocked else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= reconnectAt else { return }
        var urlStr = serverURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !urlStr.isEmpty else {
            setStatus("雲端未設定伺服器網址（本地）", connected: false)
            return
        }
        connectionURL = urlStr
        // Jupyter proxy URL（https/wss 皆可）走 adapter；
        // token 欄位不套用（認證在 URL 的 JWT 段）。
        // 其餘一律原版 wss 路徑，行為完全不變。
        if Self.isJupyterURL(urlStr) {
            ensureJupyterConnected(urlStr)
            return
        }
        if urlStr.lowercased().contains("jupyter") {
            // http/ws 明文 Jupyter：ATS 擋，明確提示改
            // https/wss，不誤走原版路徑含糊報格式錯誤。
            connectionURL = ""
            setStatus("Jupyter URL 須為 https/wss（明文 http/ws 被 ATS 擋），請重貼（本地）",
                      connected: false)
            return
        }
        jupyterMode = false
        jupyterReady = false
        jupyterCommID = nil
        if !token.isEmpty {
            urlStr += (urlStr.contains("?") ? "&" : "?") + "token=" +
                (token.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? token)
        }
        guard let url = URL(string: urlStr),
              url.scheme == "ws" || url.scheme == "wss" else {
            connectionURL = ""
            setStatus("雲端網址格式錯誤（本地）", connected: false)
            return
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 10
        let s = URLSession(configuration: cfg, delegate: self,
                           delegateQueue: nil)
        session = s
        let t = s.webSocketTask(with: url)
        t.maximumMessageSize = 4 * 1024 * 1024
        // v1.74 每條新連線重試 H.264：清上一條連線的
        // latch/編碼錯誤/無回應計時，信用對帳歸零。
        // v1.78 新連線一併 invalidate VT，首幀 keyframe
        // 以新 session 帶 SPS/PPS，不沿用舊編碼狀態。
        resetH264RetryState()
        invalidateVTSession()
        inFlight = 0
        ackedSeq = sentSeq
        needKeyframe = true
        setCurrentTask(t)
        setStatus("雲端連線中…", connected: false)
        t.resume()
        startPingWatchdog(t)
        t.send(.string("{\"type\":\"hello\",\"uplink\":\"h264\",\"imu\":true,\"memory\":true,\"memory_v\":4,\"person_boxes_v\":1,\"wall_surface_v\":1}")) { _ in }
        receiveLoop(t)
    }

    // MARK: Jupyter transport（adapter，原版 wss 並存）

    /// transport 切換判定（唯一來源）：含 "jupyter" 的
    /// https/wss URL 走 Jupyter comm adapter，其餘走
    /// 原版 wss。明文 http/ws 不認（ATS 擋，v1.96）：
    /// 貼 http Jupyter URL 明確報須改 https/wss。
    /// WarningEngine 的 urlBad 共用此判定，https Jupyter
    /// URL 不被誤判格式錯誤而提早 latch 本地深度
    /// fallback（雲端寬限期照常）。
    static func isJupyterURL(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        return s.contains("jupyter")
            && (s.hasPrefix("https://")
                || s.hasPrefix("wss://"))
    }

    /// 貼上 URL 推導 proxy base（.../proxy）與既有 kernel_id。
    /// httpBase 供 GET /api/kernels，wsBase 供 channels wss；
    /// query 原樣保留，fragment 丟棄。
    private struct JupyterTarget {
        var httpBase: URLComponents
        var wsBase: URLComponents
        var kernelID: String?
    }

    private static func jupyterTarget(_ raw: String) -> JupyterTarget? {
        guard var comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              ["https", "wss"].contains(scheme),
              comps.host != nil else { return nil }
        // percentEncodedPath 切段：JWT 段不解碼、不重編碼。
        let parts = comps.percentEncodedPath
            .split(separator: "/").map(String.init)
        var kernelID: String? = nil
        var apiIndex: Int? = nil
        if parts.count >= 2 {
            for i in 0...(parts.count - 2)
            where parts[i] == "api" && parts[i + 1] == "kernels" {
                apiIndex = i
                if i + 2 < parts.count, parts[i + 2] != "channels" {
                    kernelID = parts[i + 2]
                }
                break
            }
        }
        let baseParts: [String]
        if let proxyIndex = parts.lastIndex(of: "proxy") {
            baseParts = Array(parts[...proxyIndex])
        } else if let apiIndex {
            baseParts = Array(parts[..<apiIndex])
        } else {
            baseParts = parts
        }
        comps.percentEncodedPath = baseParts.isEmpty
            ? "" : "/" + baseParts.joined(separator: "/")
        comps.fragment = nil
        var httpBase = comps
        httpBase.scheme = "https"
        var wsBase = comps
        wsBase.scheme = "wss"
        return JupyterTarget(httpBase: httpBase, wsBase: wsBase,
                             kernelID: kernelID)
    }

    private static func jupyterURL(_ base: URLComponents,
                                   _ suffix: String) -> URL? {
        var comps = base
        comps.percentEncodedPath += suffix
        return comps.url
    }

    /// Jupyter 連線（queue 內呼叫）：URL 已含
    /// /api/kernels/<id> 直接開 channels；否則 GET
    /// {base}/api/kernels 取第一個 kernel_id 再開。失敗
    /// 依 HTTP 狀態分類（401/403 停重連、404 kernel
    /// 死、其餘指數退避），文案不含 URL/JWT。
    private func ensureJupyterConnected(_ raw: String) {
        guard !jupyterConnecting else { return }
        guard let target = Self.jupyterTarget(raw) else {
            connectionURL = ""
            setStatus("雲端網址格式錯誤（本地）", connected: false)
            return
        }
        if let kernelID = target.kernelID {
            guard let wsURL = Self.jupyterURL(
                target.wsBase,
                "/api/kernels/\(kernelID)/channels") else {
                connectionURL = ""
                setStatus("雲端網址格式錯誤（本地）", connected: false)
                return
            }
            startJupyterTask(wsURL: wsURL)
            return
        }
        guard let kernelsURL = Self.jupyterURL(
            target.httpBase, "/api/kernels") else {
            connectionURL = ""
            setStatus("雲端網址格式錯誤（本地）", connected: false)
            return
        }
        jupyterConnecting = true
        connectGeneration &+= 1
        let generation = connectGeneration
        setStatus("雲端連線中…", connected: false)
        var request = URLRequest(url: kernelsURL)
        request.timeoutInterval = 10
        request.setValue("application/json",
                         forHTTPHeaderField: "Accept")
        let httpSession = URLSession(configuration: .ephemeral)
        httpSession.dataTask(with: request) {
            [weak self] data, response, _ in
            httpSession.finishTasksAndInvalidate()
            // 只取狀態碼分類，error 原文可能含 URL 絕不
            // 顯示/log；kernel 清單只取第一個 id。
            let statusCode = (response as? HTTPURLResponse)?
                .statusCode
            var kernelID: String? = nil
            if statusCode == 200, let data,
               let list = try? JSONSerialization.jsonObject(
                   with: data) as? [[String: Any]] {
                kernelID = list.first?["id"] as? String
            }
            guard let self else { return }
            self.queue.async {
                guard generation == self.connectGeneration
                else { return }
                self.jupyterConnecting = false
                // 期間已關閉/改 URL/已有連線：舊 GET 結果
                // 丟棄，不連到使用者已換掉的位址。
                guard self.enabled, self.task == nil,
                      self.serverURL.trimmingCharacters(
                          in: .whitespacesAndNewlines) == raw
                else { return }
                guard let kernelID, !kernelID.isEmpty,
                      kernelID.allSatisfy({
                          $0.isLetter || $0.isNumber
                              || "-_.".contains($0) }),
                      let wsURL = Self.jupyterURL(
                          target.wsBase,
                          "/api/kernels/\(kernelID)/channels")
                else {
                    self.failJupyterKernelsRequest(
                        statusCode: statusCode,
                        kernelFound: kernelID != nil
                            && !(kernelID!.isEmpty))
                    return
                }
                self.startJupyterTask(wsURL: wsURL)
            }
        }.resume()
    }

    private func startJupyterTask(wsURL: URL) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 10
        let s = URLSession(configuration: cfg, delegate: self,
                           delegateQueue: nil)
        session = s
        let t = s.webSocketTask(with: wsURL)
        t.maximumMessageSize = 4 * 1024 * 1024
        // 與原版新連線相同重置（latch/VT/信用/keyframe）。
        resetH264RetryState()
        invalidateVTSession()
        inFlight = 0
        ackedSeq = sentSeq
        needKeyframe = true
        jupyterMode = true
        jupyterReady = false
        let commID = UUID().uuidString.lowercased()
        let sessionID = UUID().uuidString.lowercased()
        jupyterCommID = commID
        jupyterSessionID = sessionID
        setCurrentTask(t)
        setStatus("雲端連線中…", connected: false)
        t.resume()
        startPingWatchdog(t)
        // comm_open 無回覆語意：等 kernel comm_msg
        // data.type="ready" ack 才標 connected 並送 hello
        // 等效訊息（handleJupyterMessage），ready 前
        // sendFrame 丟幀，不送進未 ack 的 comm。
        if let text = Self.jupyterText(
            msgType: "comm_open",
            content: ["comm_id": commID,
                      "target_name": "pedestrian-cloud",
                      "data": [String: Any]()],
            sessionID: sessionID) {
            t.send(.string(text)) { _ in }
        }
        receiveLoop(t, jupyterCommID: commID)
        // ready 逾時：adapter 未註冊/kernel 未就緒時
        // comm_open 可能永遠無回覆（也無 comm_close），
        // 10 秒未 ready 就分類「adapter 未就緒」切斷
        // 退避重連，不無限卡「連線中」。
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.task === t, self.jupyterMode,
                  !self.jupyterReady,
                  self.jupyterCommID == commID else { return }
            self.pendingFailure = (
                id: ObjectIdentifier(t),
                status: "Jupyter adapter 未就緒（ready 逾時）：請確認 kernel 內 adapter 已啟動（本地）",
                stopReconnect: false)
            self.failConnection(t)
        }
    }

    private static func jupyterMessage(
        msgType: String, content: [String: Any],
        sessionID: String) -> [String: Any] {
        [
            "channel": "shell",
            "header": [
                "msg_id": UUID().uuidString.lowercased(),
                "username": "",
                "session": sessionID,
                "msg_type": msgType,
                "version": "5.3",
            ] as [String: Any],
            "parent_header": [String: Any](),
            "metadata": [String: Any](),
            "content": content,
            "buffers": [Any](),
        ]
    }

    private static func jupyterText(
        msgType: String, content: [String: Any],
        sessionID: String) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: jupyterMessage(
                msgType: msgType, content: content,
                sessionID: sessionID)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Jupyter default binary protocol：[uint32 BE nbufs]
    /// [uint32 BE offsets...][JSON][buffers...]，nbufs 含
    /// JSON 本身（offsets[0]=JSON 起點，offsets[1]=第一個
    /// buffer 起點，其後依序）。
    private static func jupyterBinary(
        msgType: String, content: [String: Any],
        sessionID: String, buffers: [Data]) -> Data? {
        guard let json = try? JSONSerialization.data(
            withJSONObject: jupyterMessage(
                msgType: msgType, content: content,
                sessionID: sessionID)) else { return nil }
        let nbufs = buffers.count + 1
        var offsets = [4 + 4 * nbufs]
        var offset = 4 + 4 * nbufs + json.count
        for buffer in buffers {
            offsets.append(offset)
            offset += buffer.count
        }
        var frame = Data()
        frame.reserveCapacity(offset)
        func appendBE32(_ value: Int) {
            var be = UInt32(value).bigEndian
            withUnsafeBytes(of: &be) {
                frame.append(contentsOf: $0)
            }
        }
        appendBE32(nbufs)
        offsets.forEach(appendBE32)
        frame.append(json)
        buffers.forEach { frame.append($0) }
        return frame
    }

    /// 解析 Jupyter binary frame（default protocol，同上）：
    /// 回傳 JSON 物件與 buffers（不含 JSON 本身）。offset
    /// 不保證對齊，逐 byte 讀 BE，不做 unaligned load。
    private static func parseJupyterBinary(
        _ data: Data) -> ([String: Any], [Data])? {
        let base = data.startIndex
        func be32(_ off: Int) -> Int? {
            guard off + 4 <= data.count else { return nil }
            return Int(data[base + off]) << 24
                | Int(data[base + off + 1]) << 16
                | Int(data[base + off + 2]) << 8
                | Int(data[base + off + 3])
        }
        guard let nbufs = be32(0), nbufs >= 1, nbufs <= 16,
              data.count >= 4 + 4 * nbufs else { return nil }
        var offsets: [Int] = []
        for i in 0..<nbufs {
            guard let value = be32(4 + 4 * i) else { return nil }
            offsets.append(value)
        }
        guard offsets[0] >= 4 + 4 * nbufs,
              offsets == offsets.sorted(),
              let last = offsets.last, last <= data.count
        else { return nil }
        let jsonEnd = nbufs > 1 ? offsets[1] : data.count
        let jsonData = data.subdata(
            in: (base + offsets[0])..<(base + jsonEnd))
        guard let obj = try? JSONSerialization.jsonObject(
            with: jsonData) as? [String: Any] else { return nil }
        var buffers: [Data] = []
        for i in 1..<nbufs {
            let end = i + 1 < nbufs ? offsets[i + 1] : data.count
            buffers.append(data.subdata(
                in: (base + offsets[i])..<(base + end)))
        }
        return (obj, buffers)
    }

    /// Jupyter 下行轉換層：comm_msg content.data.type=
    /// "result" 時 buffers[0]（原版 CGD1 整包）餵
    /// handleResult；其他 data dict 轉 JSON 字串餵
    /// handleControl（ack/pli/config_ack/fallback/net_stats
    /// 與原版同形）；"ready" 為 comm ack，標 connected 並
    /// 送 hello 等效訊息。非 comm_msg（iopub status/stream
    /// 等 broadcast）與他人 comm_id 一律忽略。task 身分
    /// 檢查沿用 handleResult/handleControl 既有機制。
    private func handleJupyterMessage(
        _ msg: URLSessionWebSocketTask.Message,
        from t: URLSessionWebSocketTask, commID: String) {
        let obj: [String: Any]
        var buffers: [Data] = []
        switch msg {
        case .data(let data):
            guard let parsed = Self.parseJupyterBinary(data)
            else { return }
            obj = parsed.0
            buffers = parsed.1
        case .string(let text):
            guard let data = text.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(
                      with: data) as? [String: Any]
            else { return }
            obj = parsed
            // text 訊息 buffers 若為 base64 字串陣列一併解；
            // 正常 kernel 帶 buffers 時走 binary frame。
            if let encoded = obj["buffers"] as? [String] {
                buffers = encoded.compactMap {
                    Data(base64Encoded: $0)
                }
            }
        @unknown default:
            return
        }
        guard let header = obj["header"] as? [String: Any],
              let msgType = header["msg_type"] as? String
        else { return }
        let content = obj["content"] as? [String: Any]
        if msgType == "comm_close" {
            // kernel 關閉 comm（target 未註冊/kernel 重啟）：
            // 分類「adapter 未就緒」切斷退避重連（adapter
            // 之後啟動仍可自動接上），不含糊報一般斷線。
            if let cid = content?["comm_id"] as? String,
               cid != commID { return }
            queue.async { [weak self] in
                guard let self, self.task === t else { return }
                self.pendingFailure = (
                    id: ObjectIdentifier(t),
                    status: "Jupyter adapter 未就緒（comm 已關閉）：請確認 kernel 內 adapter 已啟動（本地）",
                    stopReconnect: false)
                self.failConnection(t)
            }
            return
        }
        guard msgType == "comm_msg", let content else { return }
        if let cid = content["comm_id"] as? String,
           cid != commID { return }
        guard let data = content["data"] as? [String: Any],
              let type = data["type"] as? String else { return }
        switch type {
        case "ready":
            queue.async { [weak self] in
                guard let self, self.task === t,
                      self.jupyterMode, !self.jupyterReady,
                      self.jupyterCommID == commID else { return }
                self.jupyterReady = true
                self.noteConnectionAlive()
                // ready 前丟棄的 keyframe 不算數：首幀強制
                // IDR，H.264 無回應窗自 hello 起算。
                self.needKeyframe = true
                self.firstH264At = 0
                self.lastAckAt =
                    ProcessInfo.processInfo.systemUptime
                self.setStatus("雲端連線", connected: true)
                if let text = Self.jupyterText(
                    msgType: "comm_msg",
                    content: ["comm_id": commID,
                              "data": ["type": "hello",
                                       "uplink": "h264",
                                       "imu": true,
                                       "memory": true,
                                       "memory_v": 4,
                                       "person_boxes_v": 1,
                                       "wall_surface_v": 1]],
                    sessionID: self.jupyterSessionID) {
                    t.send(.string(text)) { _ in }
                }
            }
        case "result":
            if let first = buffers.first {
                // memory_v 4：result dict 可帶 pose（該包
                // CGM1 render ego pose），buffers[0]=CGM1。
                // 舊伺服器無此欄位 -> nil，補幀走 fallback。
                var pose: MemoryPose?
                if let p = data["pose"] as? [String: Any],
                   let x = (p["x"] as? NSNumber)?.doubleValue,
                   let y = (p["y"] as? NSNumber)?.doubleValue,
                   let yaw = (p["yaw_deg"] as? NSNumber)?
                       .doubleValue,
                   let tMs = (p["t_ms"] as? NSNumber)?
                       .doubleValue {
                    pose = MemoryPose(x: x, y: y,
                                      yawDeg: yaw, tMs: tMs)
                }
                // v2.39 §15：static_mask 與 pose 並列於
                // result dict（非 CGM1 payload）；畸形
                // mask 只丟牆面、退回點狀，永不斷線。
                let staticMask = Self.decodeStaticMask(
                    data["static_mask"])
                handleResult(first, from: t, pose: pose,
                             staticMask: staticMask)
            }
        default:
            if let jsonData = try? JSONSerialization.data(
                   withJSONObject: data),
               let text = String(data: jsonData,
                                 encoding: .utf8) {
                handleControl(text, from: t)
            }
        }
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask,
                             jupyterCommID: String? = nil) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                // inbound 證據刷新 watchdog（queue 保護；
                // 舊連線訊息不刷新新連線計時）。
                self.queue.async {
                    if self.task === t {
                        self.lastInboundAt = ProcessInfo
                            .processInfo.systemUptime
                    }
                }
                // v1.75 下行計數（含控制訊息，擋舊連線）
                self.lock.lock()
                let isCur = self.currentTaskID
                    == ObjectIdentifier(t)
                self.lock.unlock()
                if isCur {
                    switch msg {
                    case .data(let d): self.recordRx(d.count)
                    case .string(let s):
                        self.recordRx(s.utf8.count)
                    @unknown default: break
                    }
                }
                if let jupyterCommID {
                    // Jupyter：envelope 解析後轉回原版
                    // handleResult/handleControl（見
                    // handleJupyterMessage）。
                    self.handleJupyterMessage(
                        msg, from: t, commID: jupyterCommID)
                } else {
                    if case .data(let data) = msg {
                        self.handleResult(data, from: t)
                    }
                    if case .string(let text) = msg {
                        self.handleControl(text, from: t)
                    }
                }
                self.receiveLoop(t, jupyterCommID: jupyterCommID)
            case .failure:
                self.queue.async {
                    // v1.74 舊連線 failure 不污染新連線：
                    // 身分不符整包忽略。v1.96 統一分類
                    // （HTTP 401/403 停、404 kernel 死、
                    // adapter 未就緒、半開）+ 指數退避；
                    // clearConnectionState 含 latch/VT
                    // 重置（v1.74/78 契約不變）。
                    self.failConnection(t)
                }
            }
        }
    }

    /// server 控制訊息：ack（解碼信用）/pli（要 IDR）/
    /// config_ack（codec 協商）/fallback。
    private func handleControl(_ text: String,
                               from t: URLSessionWebSocketTask) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        queue.async { [weak self] in
            // v1.74 舊連線 control 不污染新連線（舊 ack/pli/
            // fallback/config_ack 不得 latch 或對帳新連線）。
            guard let self, self.task === t else { return }
            // server 有回話＝連線活著：退避歸零。
            self.noteConnectionAlive()
            switch type {
            case "ack":
                // 任何 ack 都刷新 lastAckAt（防 watchdog 鎖死）
                self.lastAckAt =
                    ProcessInfo.processInfo.systemUptime
                if let n = obj["seq"] as? NSNumber {
                    if n.uint64Value > self.ackedSeq {
                        self.ackedSeq = n.uint64Value
                    }
                }
            case "pli":
                self.needKeyframe = true
                // v1.73：被丟幀不回 ack，PLI 時對帳釋放信用，
                // 否則有效窗永久縮小、fps 越跑越低。
                self.ackedSeq = max(self.ackedSeq, self.sentSeq)
                self.lastAckAt =
                    ProcessInfo.processInfo.systemUptime
            case "config_ack":
                if let mv = (obj["memory_v"] as? NSNumber)?
                    .intValue {
                    self.lock.lock()
                    self.snap.negotiatedMemoryVersion = mv
                    self.lock.unlock()
                }
                // v2.39 §14.1/§15.1 硬門檻：ack 明示回
                // 1 才送人框／收牆面；缺欄位（舊 server）
                // 維持 0，不視為斷線或降級警告。
                self.lock.lock()
                self.snap.negotiatedPersonBoxesVersion =
                    (obj["person_boxes_v"] as? NSNumber)?
                        .intValue ?? 0
                self.snap.negotiatedWallSurfaceVersion =
                    (obj["wall_surface_v"] as? NSNumber)?
                        .intValue ?? 0
                self.lock.unlock()
                if (obj["imu"] as? NSNumber)?.boolValue == true {
                    self.imuAccepted = true
                    self.startIMUIfNeeded()
                }
                if (obj["codec"] as? String) == "h264" {
                    // 伺服器確認 H.264：清異常、下一幀 IDR。
                    self.needKeyframe = true
                    self.clearH264Problem(
                        status: "雲端 H.264 已協商")
                } else {
                    // 既有 notebook 若拒 H.264，仍不改送
                    // JPEG；強制 IDR 並誠實標示，缺資料
                    // 不進警告、不顯示安全。
                    self.invalidateVTSession()
                    self.noteH264Problem(
                        reason: "伺服器不支援",
                        status: "雲端伺服器未確認 H.264，維持 H.264 重試（不切 JPEG）")
                }
            case "net_stats":
                // v1.75 server 統計上下行（Howard），顯示以
                // server 為準，手機量測只作過期備援。
                if let up = obj["up_mbps"] as? NSNumber,
                   let down = obj["down_mbps"] as? NSNumber {
                    self.lock.lock()
                    self.snap.upMbps = min(max(up.doubleValue, 0), 1000)
                    self.snap.downMbps = min(max(down.doubleValue, 0), 1000)
                    self.snap.serverNetAt =
                        ProcessInfo.processInfo.systemUptime
                    self.lock.unlock()
                }
            case "vio_status":
                self.lock.lock()
                self.snap.vioStatus = obj["state"] as? String
                // VIO lost／failed／degraded：幽靈與補幀
                // 一起清掉（協議：App 停顯示幽靈），不靠
                // 2 秒過期慢慢撤；tracking／init 不清。
                if let state = self.snap.vioStatus,
                   ["lost", "failed", "degraded"].contains(state) {
                    self.clearMemoryDisplayLocked()
                }
                self.lock.unlock()
            case "fallback":
                self.invalidateVTSession()
                self.noteH264Problem(
                    reason: "伺服器要求",
                    status: "雲端伺服器要求切換 codec，維持 H.264 重試（不切 JPEG）")
            default:
                break
            }
        }
    }

    /// 下行 50B LE header + 柵格（zlib/raw；iOS 無 zstd，
    /// 伺服器須以 zlib 回傳，見部署說明）。
    private func handleResult(_ data: Data,
                              from t: URLSessionWebSocketTask,
                              pose: MemoryPose? = nil,
                              staticMask: Data? = nil) {
        let _perf = PerfSignpost.start("cloudDecode")
        defer { PerfSignpost.stop("cloudDecode", _perf) }
        // v1.74 舊連線柵格不污染新連線（先粗檢，寫入
        // snapshot 時在 lock 內再原子複檢）。
        lock.lock()
        let isCurrent = currentTaskID == ObjectIdentifier(t)
        lock.unlock()
        guard isCurrent else { return }
        // v2.18 CGM1 記憶柵格與 CGD1 同 50B header 佈局，
        // 分流到 display-only 記憶層，不碰警告柵格。
        if data.count >= 4, data[0] == 0x43, data[1] == 0x47,
           data[2] == 0x4D, data[3] == 0x31 {
            handleMemory(data, from: t, pose: pose,
                         staticMask: staticMask); return
        }
        guard data.count >= 50,
              data[0] == 0x43, data[1] == 0x47,
              data[2] == 0x44, data[3] == 0x31 else { return }
        let flags = data[5]
        func u16(_ o: Int) -> Int {
            Int(data[o]) | Int(data[o + 1]) << 8
        }
        func i64(_ o: Int) -> Int64 {
            var v: Int64 = 0
            for i in 0..<8 { v |= Int64(data[o + i]) << (8 * i) }
            return v
        }
        func u32(_ o: Int) -> Int {
            var v = 0
            for i in 0..<4 { v |= Int(data[o + i]) << (8 * i) }
            return v
        }
        let version = data[4]
        let gw = u16(6), gh = u16(8)
        // cell_m f32 LE @10（伺服器柵格變細時以 header 為準）
        let cellBits = UInt32(u32(10))
        let cellM = Double(Float(bitPattern: cellBits))
        let captureMs = i64(22)
        let resultSeq = UInt64(bitPattern: i64(14))
        let plen = u32(46)
        guard gw > 0, gh > 0, gw <= 512, gh <= 512,
              gw * gh <= 262_144,
              data.count >= 50 + plen else { return }
        let payload = data.subdata(in: 50..<(50 + plen))
        // proto2：flags bit4(0x10)=高度通道，payload =
        // 距離柵格 gw*gh + 高度柵格 gw*gh（高度 0=未知，
        // 1..254=code*0.02m，255>=5.1m）。舊 server
        // v1/無 bit4 只有距離柵格，高度 nil，雷達用示意高度。
        let hasHeight = version >= 2 && flags & 0x10 != 0
        let cellCount = gw * gh
        let expected = hasHeight ? cellCount * 2 : cellCount
        var raw: Data?
        if flags & 0x04 != 0 {           // zlib
            raw = Self.inflate(payload, expected: expected)
            if raw == nil, hasHeight {
                // 伺服器標了 bit4 卻只給距離柵格：退回無高度，
                // 不整幀丟棄、不假造高度。
                raw = Self.inflate(payload, expected: cellCount)
            }
        } else if flags & 0x02 != 0 {    // zstd：iOS 不支援
            setStatus("雲端柵格 zstd 不支援，請伺服器改 zlib（本地）")
            return
        } else {
            raw = payload
        }
        guard let raw, raw.count == expected
                || raw.count == cellCount else { return }
        let grid = raw.prefix(cellCount)
        let height: Data? = raw.count == cellCount * 2
            ? raw.suffix(cellCount) : nil
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let effCell = (cellM.isFinite && cellM >= 0.01 && cellM <= 1.0)
            ? cellM : 0.1
        // v1.77 顯示裁切 8m（Howard 雷達 8m）：JS 畫
        // dist<=8m（BEV rangeM=8.0，四處同步），只送近端
        // suffix 160 列（cell 0.05），JS 以 gridH/cellM
        // 換算座標恆等、相容舊 server。payload 約 85KB。
        // 警告 warnGrid 保持全尺寸，聚類邏輯零變動。
        let keepRows = min(gh, max(1,
            Int((8.0 / effCell).rounded(.up))))
        let displayGrid = Data(grid.suffix(keepRows * gw))
        let displayHeight = height.map {
            Data($0.suffix(keepRows * gw)) }
        // v1.91：不再 base64 編碼顯示柵格（raw Data 直存
        // snapshot）；警告 fullGrid 同源全尺寸不變。
        let fullGrid = Data(grid)
        let fullHeight = height.map { Data($0) }
        queue.async { [weak self] in
            guard let self, self.task === t else { return }
            self.noteConnectionAlive()
            if resultSeq > self.ackedSeq {
                self.ackedSeq = resultSeq
                self.lastAckAt = ProcessInfo.processInfo.systemUptime
            }
            let age = Double(max(0, nowMs - captureMs))
            self.ageEMAms = self.ageEMAms == 0 ? age
                : self.ageEMAms * 0.8 + age * 0.2
            // v1.73：幀齡只記錄不降 fps（Howard 保持 30 幀）。
            _ = self.ageEMAms
        }
        lock.lock()
        guard currentTaskID == ObjectIdentifier(t) else {
            lock.unlock(); return
        }
        snap.gridData = displayGrid
        snap.heightData = displayHeight
        snap.gridW = gw
        snap.gridH = keepRows
        snap.cellM = effCell
        snap.gridSeq += 1
        snap.ageMs = Int(max(0, nowMs - captureMs))
        snap.synthetic = flags & 0x01 != 0
        warnGrid = fullGrid
        warnHeight = fullHeight
        warnGridW = gw
        warnGridH = gh
        warnCellM = effCell
        warnCaptureMs = captureMs
        snap.connected = true
        snap.codec = "h264"
        // H.264 異常原因每幀保留在 status，不被「雲端
        // 連線」蓋掉；有柵格回來代表解碼恢復。
        if snap.latchReason != nil {
            snap.latchReason = nil
        }
        snap.status = snap.synthetic ? "雲端合成深度（驗證）"
            : snap.latchReason.map {
                "雲端連線·H.264（\($0)）"
              } ?? "雲端連線"
        lastGridUptime = ProcessInfo.processInfo.systemUptime
        recvTimes.append(lastGridUptime)
        lock.unlock()
        // v1.70 到達觸發顯示推送（timer 30Hz 採樣平均加
        // 16.7ms 相位延遲且會跳幀）；lock 外 post 不阻塞
        // 警告路徑，節流/mailbox 在 WebBridge 把關。
        NotificationCenter.default.post(
            name: .cloudGridReceived, object: self)
    }

    // MARK: v2.18 IMU 上行 + CGM1 記憶（display-only）

    private func startIMUIfNeeded() {
        guard imuAccepted, memoryEnabled, enabled,
              !imuRunning, task != nil else { return }
        guard imuMotion.isAccelerometerAvailable,
              imuMotion.isGyroAvailable else { return }
        imuRunning = true
        imuBatch = []
        imuGyroBatch = []
        imuMotion.accelerometerUpdateInterval = 0.01
        imuMotion.gyroUpdateInterval = 0.01
        // raw accel 含重力（g 單位，server 轉 m/s^2 並反號）；
        // gyro rad/s。時間戳 host clock 秒，與幀同域。
        imuMotion.startAccelerometerUpdates(to: imuQueue) {
            [weak self] data, _ in
            guard let self, let data else { return }
            let a = data.acceleration
            let g = self.imuMotion.gyroData?.rotationRate
            let sample: [Double] = [data.timestamp, a.x, a.y, a.z,
                          g?.x ?? 0, g?.y ?? 0, g?.z ?? 0]
            self.queue.async {
                guard self.imuRunning else { return }
                // 補幀用 up 向量：原始加速度含重力（靜止
                // 指向下），反號正規化後低通（α=0.15，
                // 100Hz 約 65ms 時間常數），走路加速度
                // 尖峰不直接污染 ω·up 投影。queue 保護。
                if let up = MemoryYawCompensator.upVector(
                    accelX: a.x, accelY: a.y, accelZ: a.z) {
                    if let old = self.memoryUpVector {
                        let bx = old.x * 0.85 + up.x * 0.15
                        let by = old.y * 0.85 + up.y * 0.15
                        let bz = old.z * 0.85 + up.z * 0.15
                        let m = (bx * bx + by * by + bz * bz)
                            .squareRoot()
                        if m > 0.5 {
                            self.memoryUpVector =
                                (bx / m, by / m, bz / m)
                        }
                    } else {
                        self.memoryUpVector = up
                    }
                }
                // 停止偵測（無幀提交 >2s）即停送 IMU，
                // 不無限上傳（隱私/耗電）。
                guard ProcessInfo.processInfo.systemUptime
                        - self.lastSubmitUptime < 2 else {
                    self.imuBatch = []; return
                }
                self.imuBatch.append(sample)
                if self.imuBatch.count >= 5 {
                    self.flushIMUBatch()
                }
            }
        }
        imuMotion.startGyroUpdates(to: imuQueue) {
            [weak self] data, _ in
            guard let self, let data else { return }
            let r = data.rotationRate
            let sample: [Double] = [data.timestamp, r.x, r.y, r.z]
            self.queue.async {
                guard self.imuRunning else { return }
                // 空間記憶補幀積分（顯示 only）：重用既有
                // 100Hz 陀螺儀，不新開 motion manager。
                // 時間戳 host clock 與 CGM1 到達 uptime
                // 同域；150ms 凍結在 compensator 內裁切。
                if let up = self.memoryUpVector {
                    self.lock.lock()
                    self.memoryYaw.integrate(
                        gyroX: r.x, gyroY: r.y, gyroZ: r.z,
                        upX: up.x, upY: up.y, upZ: up.z,
                        at: data.timestamp)
                    self.lock.unlock()
                }
                guard ProcessInfo.processInfo.systemUptime
                        - self.lastSubmitUptime < 2 else {
                    self.imuGyroBatch = []; return
                }
                if let last = self.imuGyroBatch.last,
                   sample[0] <= last[0] { return }
                self.imuGyroBatch.append(sample)
                if self.imuGyroBatch.count > 200 {
                    self.imuGyroBatch.removeFirst(
                        self.imuGyroBatch.count - 200)
                }
            }
        }
    }

    private func stopIMU(clearAccepted: Bool = true) {
        if clearAccepted { imuAccepted = false }
        guard imuRunning else { return }
        imuRunning = false
        imuBatch = []
        imuGyroBatch = []
        imuMotion.stopAccelerometerUpdates()
        imuMotion.stopGyroUpdates()
    }

    private func flushIMUBatch() {
        guard imuRunning, imuAccepted, let t = task,
              !imuBatch.isEmpty else { imuBatch = []; return }
        let batch = imuBatch; imuBatch = []
        let gyroBatch = imuGyroBatch; imuGyroBatch = []
        // mono（開機秒）↔ epoch 配對，server 對齊幀時間
        let epochMs = Date().timeIntervalSince1970 * 1000
        let monoSec = ProcessInfo.processInfo.systemUptime
        var obj: [String: Any] = ["type": "imu_batch",
                                  "hz": 100, "samples": batch,
                                  "epoch_ms": epochMs,
                                  "mono_s": monoSec]
        if !gyroBatch.isEmpty {
            obj["gyro"] = gyroBatch
            obj["imu_v"] = 2
        }
        guard let d = try? JSONSerialization.data(
                withJSONObject: obj),
              let text = String(data: d, encoding: .utf8)
        else { return }
        if jupyterMode {
            guard jupyterReady, let commID = jupyterCommID,
                  let msg = Self.jupyterText(
                    msgType: "comm_msg",
                    content: ["comm_id": commID, "data": obj],
                    sessionID: jupyterSessionID) else { return }
            t.send(.string(msg)) { _ in }
        } else {
            t.send(.string(text)) { _ in }
        }
    }

    private func handleMemory(_ data: Data,
                              from t: URLSessionWebSocketTask,
                              pose: MemoryPose? = nil,
                              staticMask: Data? = nil) {
        guard memoryEnabled, data.count >= 50 else { return }
        let flags = data[5]
        func u16(_ o: Int) -> Int {
            Int(data[o]) | Int(data[o + 1]) << 8
        }
        func u32(_ o: Int) -> Int {
            var v = 0
            for i in 0..<4 { v |= Int(data[o + i]) << (8 * i) }
            return v
        }
        let gw = u16(6), gh = u16(8)
        let cellM = Double(Float(bitPattern: UInt32(u32(10))))
        let plen = u32(46)
        guard gw > 0, gh > 0, gw <= 512, gh <= 512,
              gw * gh <= 262_144,
              data.count >= 50 + plen else { return }
        let payload = data.subdata(in: 50..<(50 + plen))
        // v3 flags bit4: payload = 距離格 + 高度格（3D重建柱高）
        let hasHeight = flags & 0x10 != 0
        let expected = gw * gh * (hasHeight ? 2 : 1)
        var raw: Data? = payload
        if flags & 0x04 != 0 {
            raw = Self.inflate(payload, expected: expected)
            if raw == nil, hasHeight {
                raw = Self.inflate(payload, expected: gw * gh)
            }
        }
        guard let raw, raw.count == expected
                || raw.count == gw * gh else { return }
        lock.lock()
        guard currentTaskID == ObjectIdentifier(t) else {
            lock.unlock(); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let rawOcc = Data(raw.prefix(gw * gh))
        let rawHeight = raw.count == gw * gh * 2
            ? Data(raw.suffix(gw * gh)) : nil
        // v2.37 直接渲染（Howard：「我不要這個功能」
        // 「直接渲染」）：原始柵格直存 snap，Metal／
        // Canvas 畫這份，不做任何顯示穩定加工。
        snap.memoryData = rawOcc
        snap.memoryHeightData = rawHeight
        // v2.39 §15.3：僅 ack wall_surface_v=1 且
        // mask 有效且與 CGM1 header 400x400 一致才
        // 存牆面；缺席／畸形／舊 server 一律 nil，
        // 本幀退回現行點狀渲染（grid/pose 照常）。
        snap.memoryStaticMask =
            (snap.negotiatedWallSurfaceVersion == 1
             && gw == 400 && gh == 400
             && staticMask?.count == 20_000)
            ? staticMask : nil
        // 補幀基準：新封包到達歸零校正，之後 150ms 內
        // 陀螺儀積分轉角補顯示（只動顯示層）。
        memoryYaw.notePacketArrival(at: now, pose: pose)
        snap.memoryW = gw; snap.memoryH = gh
        snap.memoryVersion = Int(data[4])
        snap.memoryCellM = (cellM.isFinite && cellM >= 0.01
            && cellM <= 1.0) ? cellM : 0.1
        snap.memorySeq += 1
        lastMemoryUptime = now
        lock.unlock()
    }

    /// v2.39 §15.2/§15.4 static mask 解碼：dict
    /// {w:400,h:400,encoding:"zlib+base64-bitmask",
    /// data:base64(zlib(bitmask))}，解壓恰 20000B，
    /// bit i=row*400+col、byte i//8、bit i%8（LSB
    /// first）。任一畸形回 nil（該幀點狀 fallback），
    /// 不斷線、不影響 CGM1 grid/pose。
    private static func decodeStaticMask(_ raw: Any?) -> Data? {
        guard let dict = raw as? [String: Any],
              (dict["w"] as? NSNumber)?.intValue == 400,
              (dict["h"] as? NSNumber)?.intValue == 400,
              (dict["encoding"] as? String)
                == "zlib+base64-bitmask",
              let b64 = dict["data"] as? String,
              let compressed = Data(base64Encoded: b64)
        else { return nil }
        return inflate(compressed, expected: 20_000)
    }

    /// v2.39 §14 人框快取更新（WarningEngine 偵測完成
    /// 後呼叫，任意佇列）：只收 superClass .person，
    /// conf 降冪、至多 8 框，座標 clamp 0..1。
    /// 座標映射：Detection.bbox 已是原圖正規化、左上
    /// 原點（Detector 以 validRect 反解 letterbox）；
    /// 相機 buffer 720x1280 直向，雲端編碼僅等比縮放
    /// 0.533（scaledNV12 無 crop/rotate），故正規化
    /// 座標與送出幀影像空間完全一致、不需換算。
    /// 空清單照存（偵測完成、無人，語意同 §14.2 []）；
    /// 偵測失敗不呼叫此函式，快取過期後欄位省略。
    func updatePersonBoxes(detections: [Detection],
                           captureMonoNs: Int64) {
        let boxes: [[Double]] = detections
            .filter { $0.superClass == .person }
            .sorted { $0.score > $1.score }
            .prefix(8)
            .compactMap { det in
                let b = det.bbox
                let conf = Double(det.score)
                guard b.minX.isFinite, b.minY.isFinite,
                      b.maxX.isFinite, b.maxY.isFinite,
                      conf.isFinite else { return nil }
                func clamp01(_ v: Double) -> Double {
                    min(max(v, 0), 1)
                }
                let x0 = clamp01(Double(b.minX))
                let y0 = clamp01(Double(b.minY))
                let x1 = clamp01(Double(b.maxX))
                let y1 = clamp01(Double(b.maxY))
                guard x1 > x0, y1 > y0 else { return nil }
                return [x0, y0, x1, y1, clamp01(conf)]
            }
        lock.lock()
        // 只接受不舊於現有快取的偵測幀，晚返回的舊
        // 結果不覆蓋新框。
        if cachedPersonBoxes == nil
            || captureMonoNs >= cachedPersonBoxesMonoNs {
            cachedPersonBoxes = boxes
            cachedPersonBoxesMonoNs = captureMonoNs
        }
        lock.unlock()
    }

    private static func inflate(_ data: Data, expected: Int) -> Data? {
        // zlib 串流：跳 2B header 用 raw deflate 解
        guard data.count > 2 else { return nil }
        let raw = data.dropFirst(2)
        var dst = Data(count: expected)
        let n = dst.withUnsafeMutableBytes { dstPtr in
            raw.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                    expected,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                    raw.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == expected ? dst : nil
    }

    /// 相機幀入口（任意佇列）：目標 30fps、latest-frame-wins
    /// mailbox=1。編碼/傳送忙碌時覆寫 pending 為最新幀，
    /// 舊 pending 丟棄，絕不排隊舊幀。
    /// 上行固定 H.264：540x960 級縮放、annexB、meta
    /// codec=h264；focal_px 同步 x0.533、meta 帶 proto:2
    /// 與實際編碼尺寸。節拍 slot 排程 + 4ms 容差。
    /// appTiltDeg 為 App 定義（90=手機直立、光軸水平）；
    /// 伺服器 tilt_deg 定義相反（光軸俯角：0=平視、
    /// 90=朝正下方），送出時轉 90-appTilt。舊版直接送
    /// App tilt，伺服器把直立當朝下投影，牆面被地面
    /// 過濾吃掉（P0）。headingDeg 為 attitude yaw（原點
    /// 任意、右轉為正，伺服器融合只用差值）；speedMps
    /// 為融合量測步速，未量測/過期傳 nil 不送（伺服器
    /// 無 speed 不做前進補償，不假造）。
    // MARK: v1.72 H.264 上行
    private struct SubmitRequest {
        let buffer: CVPixelBuffer
        let appTiltDeg: Double
        let phoneHeightM: Double
        let focalPx: Double
        let fovDeg: Double?
        let fovSource: String?
        let headingDeg: Double?
        let speedMps: Double?
        let captureMs: Int64
        let captureMonoNs: Int64
        let rollDeg: Double
    }

    private final class PendingMeta {
        var meta: [String: Any]
        var seq: UInt64
        // v1.74 編碼所屬連線：VT callback 非同步，舊連線
        // 編碼結果/錯誤不得送進新連線。
        var task: URLSessionWebSocketTask?
        init(_ m: [String: Any], _ s: UInt64,
             task: URLSessionWebSocketTask?) {
            meta = m; seq = s; self.task = task
        }
    }

    private func makeVTSession(w: Int, h: Int) -> Bool {
        if vtSession != nil, vtEncodeW == w, vtEncodeH == h {
            return true
        }
        if vtSession != nil {
            invalidateVTSession()
        }
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(w), height: Int32(h),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { refCon, sourceRefCon, status,
                              infoFlags, sampleBuffer in
                guard let sourceRefCon else { return }
                let pending = Unmanaged<PendingMeta>
                    .fromOpaque(sourceRefCon).takeRetainedValue()
                guard let refCon else { return }
                let client = Unmanaged<CloudGaussianClient>
                    .fromOpaque(refCon).takeUnretainedValue()
                client.queue.async {
                    client.handleEncoded(pending, status: status,
                                         sampleBuffer: sampleBuffer)
                }
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session)
        guard status == noErr, let session else { return false }
        func set(_ key: CFString, _ value: Any) {
            VTSessionSetProperty(session, key: key,
                                 value: value as CFTypeRef)
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0)
        set(kVTCompressionPropertyKey_AllowTemporalCompression, true)
        set(kVTCompressionPropertyKey_ProfileLevel,
            kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, 2_500_000)
        set(kVTCompressionPropertyKey_DataRateLimits,
            [375_000, 1.0] as [Any])
        set(kVTCompressionPropertyKey_ExpectedFrameRate, targetFps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval,
            Self.maxKeyFrameInterval)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
            Self.maxKeyFrameIntervalDuration)
        VTCompressionSessionPrepareToEncodeFrames(session)
        vtSession = session
        vtEncodeW = w
        vtEncodeH = h
        needKeyframe = true
        return true
    }

    private func scaledNV12(_ buffer: CVPixelBuffer,
                            w: Int, h: Int) -> CVPixelBuffer? {
        if scaledPool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey:
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: w,
                kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary,
                                    &scaledPool)
        }
        guard let pool = scaledPool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                == kCVReturnSuccess, let out else { return nil }
        let scaleX = CGFloat(w) / CGFloat(CVPixelBufferGetWidth(buffer))
        let scaleY = CGFloat(h) / CGFloat(CVPixelBufferGetHeight(buffer))
        let img = CIImage(cvPixelBuffer: buffer).transformed(
            by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        ci.render(img, to: out)
        return out
    }

    private func handleEncoded(_ pending: PendingMeta,
                               status: OSStatus,
                               sampleBuffer: CMSampleBuffer?) {
        // v1.91 vtCallback：VT 非同步 callback 本體
        // （annexB 拆包 + sendFrame 組裝/送出）獨立計，
        // 與 vtEncode（縮放+同步提交）分開，不混算。
        let _perf = PerfSignpost.start("vtCallback")
        defer { PerfSignpost.stop("vtCallback", _perf) }
        func release() {
            releaseSubmitAndDrainLatest()
        }
        // v1.74 舊連線編碼回呼整包丟棄（不計 encodeErrors、
        // 不把舊幀送進新連線）。
        guard task === pending.task else { release(); return }
        guard status == noErr, let sampleBuffer,
              let au = Self.annexB(sampleBuffer) else {
            needKeyframe = true
            encodeErrors += 1
            if encodeErrors >= 3 {
                invalidateVTSession()
                noteH264Problem(
                    reason: "編碼失敗",
                    status: "雲端 H.264 編碼失敗，重建編碼器重試（不切 JPEG）")
            }
            release(); return
        }
        encodeErrors = 0
        var meta = pending.meta
        meta["keyframe"] = au.keyframe
        sendFrame(meta: meta, payload: au.data, seq: pending.seq)
        release()
    }

    private static func annexB(_ sb: CMSampleBuffer)
        -> (data: Data, keyframe: Bool)? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let block = CMSampleBufferGetDataBuffer(sb) else {
            return nil
        }
        var keyframe = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(
                sb, createIfNecessary: false),
           CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(
                CFArrayGetValueAtIndex(atts, 0),
                to: CFDictionary.self)
            if let v = CFDictionaryGetValue(
                    dict, Unmanaged.passUnretained(
                        kCMSampleAttachmentKey_NotSync).toOpaque()),
               CFBooleanGetValue(unsafeBitCast(
                    v, to: CFBoolean.self)) {
                keyframe = false
            }
        }
        var out = Data()
        let start: [UInt8] = [0, 0, 0, 1]
        if keyframe {
            for i in 0..<2 {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
                guard st == noErr, let ptr, size > 0 else { return nil }
                out.append(contentsOf: start)
                out.append(ptr, count: size)
            }
        }
        var total = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &total,
                dataPointerOut: &dataPtr) == noErr,
              let dataPtr else { return nil }
        let raw = Data(bytes: dataPtr, count: total)
        var off = 0
        while off + 4 <= raw.count {
            let len = Int(raw[off]) << 24 | Int(raw[off + 1]) << 16
                | Int(raw[off + 2]) << 8 | Int(raw[off + 3])
            guard len > 0, off + 4 + len <= raw.count else { return nil }
            out.append(contentsOf: start)
            out.append(raw.subdata(in: (off + 4)..<(off + 4 + len)))
            off += 4 + len
        }
        return out.isEmpty ? nil : (out, keyframe)
    }

    private func sendFrame(meta: [String: Any], payload: Data,
                           seq: UInt64) {
        guard let t = task,
              let metaData = try? JSONSerialization.data(
                withJSONObject: meta) else { return }
        var msg = Data()
        var lenBE = UInt32(metaData.count).bigEndian
        withUnsafeBytes(of: &lenBE) { msg.append(contentsOf: $0) }
        msg.append(metaData)
        msg.append(payload)
        // Jupyter：原版整包原樣進 comm_msg buffers[0]，
        // 外層只加 Jupyter envelope，content.data 帶
        // type=frame 與 seq 供 kernel 對幀；ready 前丟幀
        // （comm 未 ack）並強制下一幀 IDR 補被丟 keyframe。
        // 原版模式 wire 即整包，行為完全不變。
        let wire: Data
        if jupyterMode {
            guard jupyterReady, let commID = jupyterCommID,
                  let frame = Self.jupyterBinary(
                      msgType: "comm_msg",
                      content: ["comm_id": commID,
                                "data": ["type": "frame",
                                         "seq": NSNumber(
                                             value: seq)]],
                      sessionID: jupyterSessionID,
                      buffers: [msg]) else {
                needKeyframe = true
                return
            }
            wire = frame
        } else {
            wire = msg
        }
        sentSeq = max(sentSeq, seq)
        inFlight += 1
        let msgBytes = wire.count
        t.send(.data(wire)) { [weak self] err in
            if err == nil { self?.recordTx(msgBytes) }
            self?.queue.async {
                // v1.74 舊連線 send completion 不污染新連線：
                // 不扣新連線 inFlight、不 cancel 新 task。
                guard let self, self.task === t else { return }
                self.inFlight = max(0, self.inFlight - 1)
                if err != nil {
                    // v1.96 send-error 與 receive-failure
                    // 統一分類+退避；clearConnectionState
                    // 含 v1.74 latch 四欄重置、v1.78
                    // invalidate VT/取消探測計時。
                    self.failConnection(t)
                }
            }
        }
    }

    func submit(buffer: CVPixelBuffer, appTiltDeg: Double,
                phoneHeightM: Double, focalPx: Double,
                fovDeg: Double? = nil, fovSource: String? = nil,
                headingDeg: Double? = nil,
                speedMps: Double? = nil,
                capturePtsSeconds: Double,
                rollDeg: Double = 0) {
        guard enabled else { return }
        // Capture-time stamps (never submit/meta time): host PTS
        // is same clock domain as IMU timestamps.
        let hostNow = CMTimeGetSeconds(
            CMClockGetTime(CMClockGetHostTimeClock()))
        let delay = hostNow - capturePtsSeconds
        guard capturePtsSeconds.isFinite, capturePtsSeconds > 0,
              delay.isFinite, delay >= -0.1, delay <= 2.0
        else { return }  // fail-closed: no fake timestamp
        let captureMs = Int64(
            (Date().timeIntervalSince1970 * 1000
             - delay * 1000).rounded())
        let captureMonoNs = Int64(
            (capturePtsSeconds * 1_000_000_000).rounded())
        let request = SubmitRequest(
            buffer: buffer, appTiltDeg: appTiltDeg,
            phoneHeightM: phoneHeightM, focalPx: focalPx,
            fovDeg: fovDeg, fovSource: fovSource,
            headingDeg: headingDeg, speedMps: speedMps,
            captureMs: captureMs,
            captureMonoNs: captureMonoNs,
            rollDeg: rollDeg.isFinite
                ? min(max(rollDeg, -45), 45) : 0)
        lock.lock()
        if submitBusy {
            // watchdog：callback 遺失不死鎖
            if ProcessInfo.processInfo.systemUptime
                - submitBusySince > 0.5 {
                submitBusy = false
                latestSubmit = nil
            } else {
                // latest-frame-wins：忙碌時只留最新幀
                latestSubmit = request
                lock.unlock(); return
            }
        }
        submitBusy = true
        submitBusySince = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        queue.async { [weak self] in
            self?.processSubmit(request)
        }
    }

    /// queue 內處理一幀：固定 H.264，失敗誠實標示、不切 JPEG。
    private func processSubmit(_ request: SubmitRequest) {
        func release() {
            releaseSubmitAndDrainLatest()
        }
        let buffer = request.buffer
        let captureMs = request.captureMs
        lastSubmitUptime = ProcessInfo.processInfo.systemUptime
        ensureConnected()
        guard task != nil, inFlight < 8 else {
            release(); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        // v1.73 信用檢查在 slot/seq 消耗之前：窗滿丟幀
        // 不燒 slot，信用釋放後下一幀立刻能送。
        if !needKeyframe, sentSeq >= ackedSeq,
           sentSeq - ackedSeq >= 12 {
            if now - lastAckAt > 1.0 {
                ackedSeq = sentSeq
                needKeyframe = true
                lastAckAt = now  // 強制 IDR 限 1/s
            } else {
                release(); return
            }
        }
        if now + 0.016 < nextSlotUptime {
            release(); return
        }
        nextSlotUptime = max(now, nextSlotUptime)
            + 1.0 / targetFps
        seq += 1
        let seq = self.seq
        let scale: CGFloat = 0.533
        let w = Int((CGFloat(CVPixelBufferGetWidth(buffer))
            * scale).rounded()) & ~1
        let h = Int((CGFloat(CVPixelBufferGetHeight(buffer))
            * scale).rounded()) & ~1
        var meta: [String: Any] = [
            "proto": 2,
            "depth_model": depthModel,
            "seq": seq,
            "capture_pts_ms": captureMs,
            "capture_mono_ns": request.captureMonoNs,
            "roll_deg": request.rollDeg,
            "tilt_deg": min(90, max(-30, 90 - request.appTiltDeg)),
            "phone_height_m": request.phoneHeightM,
            "focal_px": request.focalPx * Double(scale),
            "focal_px_x": request.focalPx * Double(scale),
            "focal_px_y": request.focalPx * Double(scale),
            "width": w, "height": h,
        ]
        if let headingDeg = request.headingDeg, headingDeg.isFinite {
            var hd = headingDeg.truncatingRemainder(
                dividingBy: 360)
            if hd < 0 { hd += 360 }
            meta["heading_deg"] = hd
        }
        if let speedMps = request.speedMps, speedMps.isFinite {
            meta["speed_mps"] = min(max(speedMps, 0), 6)
        }
        if let fovDeg = request.fovDeg, fovDeg.isFinite {
            meta["fov_deg"] = fovDeg
        }
        if let fovSource = request.fovSource {
            meta["fov_source"] = fovSource
        }
        // v2.39 §14.2（checker 修正）：雲端幀在
        // detectBatch 前送出，人框附後續幀 meta +
        // person_boxes_mono_ns（偵測幀 capture mono，
        // 與 capture_mono_ns 同域，server 據此對齊
        // 該幀深度點）。僅 ack person_boxes_v=1 後
        // 送；無完成偵測或快取逾 500ms（偵測停擺）
        // 省略欄位（unknown），不以 [] 冒充無人；
        // 永不等框、永不延遲送幀。
        lock.lock()
        let personBoxesAccepted =
            snap.negotiatedPersonBoxesVersion == 1
        let cachedBoxes = cachedPersonBoxes
        let cachedMonoNs = cachedPersonBoxesMonoNs
        lock.unlock()
        if personBoxesAccepted, let cachedBoxes {
            let deltaNs = request.captureMonoNs - cachedMonoNs
            if deltaNs >= 0, deltaNs <= 500_000_000 {
                meta["person_boxes"] = cachedBoxes
                meta["person_boxes_mono_ns"] = cachedMonoNs
            }
        }
        // H.264 無 ack 2.5s：強制 IDR 重試，不切 JPEG。
        if firstH264At > 0,
           now - firstH264At > 2.5,
           lastAckAt < firstH264At {
            invalidateVTSession()
            noteH264Problem(
                reason: "無回應2.5s",
                status: "雲端 H.264 無回應，強制關鍵幀重試（不切 JPEG）")
        }
        meta["codec"] = "h264"
        let _perf = PerfSignpost.start("vtEncode")
        defer { PerfSignpost.stop("vtEncode", _perf) }
        guard makeVTSession(w: w, h: h),
              let vt = vtSession else {
            noteH264Problem(
                reason: "編碼器建立失敗",
                status: "雲端 H.264 編碼器建立失敗，稍後重試（不切 JPEG）")
            release(); return
        }
        guard let scaled = scaledNV12(buffer, w: w, h: h)
        else {
            noteH264Problem(
                reason: "縮放失敗",
                status: "雲端 H.264 縮放失敗，本幀丟棄（不切 JPEG）")
            release(); return
        }
        if firstH264At == 0 { firstH264At = now }
        lock.lock(); snap.codec = "h264"
        lock.unlock()
        var frameProps: [CFString: Any]? = nil
        if needKeyframe {
            frameProps = [
                kVTEncodeFrameOptionKey_ForceKeyFrame: true]
            needKeyframe = false
        }
        let pending = PendingMeta(meta, seq, task: task)
        let pendingRef = Unmanaged.passRetained(pending)
        let st = VTCompressionSessionEncodeFrame(
            vt, imageBuffer: scaled,
            presentationTimeStamp: CMTime(
                value: request.captureMonoNs, timescale: 1_000_000_000),
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: frameProps as CFDictionary?,
            sourceFrameRefcon: pendingRef.toOpaque(),
            infoFlagsOut: nil)
        if st != noErr {
            pendingRef.release()
            needKeyframe = true
            encodeErrors += 1
            if encodeErrors >= 3 {
                invalidateVTSession()
                noteH264Problem(
                    reason: "編碼失敗",
                    status: "雲端 H.264 編碼失敗，重建編碼器重試（不切 JPEG）")
            }
            release()
        }
        // 成功：submitBusy 由 callback 釋放
    }
}
