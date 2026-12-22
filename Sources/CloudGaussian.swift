import Foundation
import CoreVideo
import CoreImage
import Compression

/// 雲端高斯輔助（驗證期最小版）：送 JPEG 幀到雲端伺服器，
/// 收距離場柵格（協定見 cloud-gaussian/server/protocol.py）。
/// 本地行人追蹤與警告決策不變；雲端只供雷達形體顯示，
/// 斷線/過期即移除雲端層、回本地。預設關。
final class CloudGaussianClient: NSObject, URLSessionWebSocketDelegate {
    static let shared = CloudGaussianClient()

    struct Snapshot {
        var enabled = false
        var connected = false
        var status = "雲端關閉"
        var recvFps: Double = 0
        var ageMs: Int? = nil
        var gridB64: String? = nil   // 100x100 bytes base64
        var synthetic = false
    }

    private let lock = NSLock()
    private var snap = Snapshot()
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var seq: UInt64 = 0
    private var sending = false
    private var submitBusy = false   // lock 保護，入口同步擋
    private var lastSendUptime: TimeInterval = 0
    private var recvTimes: [TimeInterval] = []
    private var lastGridUptime: TimeInterval = 0
    private var reconnectAt: TimeInterval = 0
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "cloud-gaussian",
                                      qos: .userInitiated)

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "cloudGaussianEnabled") }
        set {
            UserDefaults.standard.set(newValue,
                                      forKey: "cloudGaussianEnabled")
            if !newValue { disconnect(status: "雲端關閉") }
        }
    }
    var serverURL: String {
        get { UserDefaults.standard.string(
                forKey: "cloudGaussianURL") ?? "" }
        set { UserDefaults.standard.set(
                newValue, forKey: "cloudGaussianURL") }
    }
    var token: String {
        get { UserDefaults.standard.string(
                forKey: "cloudGaussianToken") ?? "" }
        set { UserDefaults.standard.set(
                newValue, forKey: "cloudGaussianToken") }
    }

    /// 雲端健康：已開啟、已連線、且最近一張距離場
    /// 在 500ms 內到達。本地深度停跑只認這個狀態；
    /// 斷線/無新資料超過 500ms 即不健康，本地深度
    /// 下一幀自動恢復（不補幀、不假裝雲端還在）。
    var isHealthy: Bool {
        guard enabled else { return false }
        lock.lock(); defer { lock.unlock() }
        return snap.connected
            && ProcessInfo.processInfo.systemUptime
                - lastGridUptime <= 0.5
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        var s = snap
        s.enabled = enabled
        let now = ProcessInfo.processInfo.systemUptime
        recvTimes.removeAll { now - $0 > 2 }
        s.recvFps = recvTimes.count >= 2
            ? Double(recvTimes.count - 1) /
              max(0.001, (recvTimes.last ?? now) - (recvTimes.first ?? now))
            : 0
        if s.gridB64 != nil, now - lastGridUptime > 0.8 {
            s.gridB64 = nil            // stale 移除，不冒充新鮮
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

    private func disconnect(status: String) {
        queue.async { [weak self] in
            self?.task?.cancel(with: .goingAway, reason: nil)
            self?.task = nil
            self?.setStatus(status, connected: false)
        }
    }

    private func ensureConnected() {
        guard enabled else { return }
        if task != nil { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= reconnectAt else { return }
        var urlStr = serverURL.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !urlStr.isEmpty else {
            setStatus("雲端未設定伺服器網址（本地）", connected: false)
            return
        }
        if !token.isEmpty {
            urlStr += (urlStr.contains("?") ? "&" : "?") + "token=" +
                (token.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? token)
        }
        guard let url = URL(string: urlStr),
              url.scheme == "ws" || url.scheme == "wss" else {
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
        task = t
        setStatus("雲端連線中…", connected: false)
        t.resume()
        receiveLoop(t)
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                if case .data(let data) = msg { self.handleResult(data) }
                self.receiveLoop(t)
            case .failure:
                self.queue.async {
                    if self.task === t { self.task = nil }
                    self.reconnectAt =
                        ProcessInfo.processInfo.systemUptime + 2
                    self.setStatus("雲端斷線（本地）", connected: false)
                }
            }
        }
    }

    /// 下行 50B LE header + 柵格（zlib/raw；iOS 無 zstd，
    /// 伺服器須以 zlib 回傳，見部署說明）。
    private func handleResult(_ data: Data) {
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
        let gw = u16(6), gh = u16(8)
        let captureMs = i64(22)
        let plen = u32(46)
        guard gw > 0, gh > 0, data.count >= 50 + plen else { return }
        let payload = data.subdata(in: 50..<(50 + plen))
        var grid: Data?
        if flags & 0x04 != 0 {           // zlib
            grid = Self.inflate(payload, expected: gw * gh)
        } else if flags & 0x02 != 0 {    // zstd：iOS 不支援
            setStatus("雲端柵格 zstd 不支援，請伺服器改 zlib（本地）")
            return
        } else {
            grid = payload
        }
        guard let grid, grid.count == gw * gh else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        lock.lock()
        snap.gridB64 = grid.base64EncodedString()
        snap.ageMs = Int(max(0, nowMs - captureMs))
        snap.synthetic = flags & 0x01 != 0
        snap.connected = true
        snap.status = snap.synthetic ? "雲端合成深度（驗證）" : "雲端連線"
        lastGridUptime = ProcessInfo.processInfo.systemUptime
        recvTimes.append(lastGridUptime)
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

    /// 相機幀入口（任意佇列）：目標 60fps、mailbox=1，
    /// 編碼/傳送忙碌即丟新幀，絕不排隊舊幀。
    func submit(buffer: CVPixelBuffer, tiltDeg: Double,
                phoneHeightM: Double, focalPx: Double) {
        guard enabled else { return }
        // 入口同步擋：編碼/傳送忙碌直接丟新幀，不進
        // 佇列排隊（舊版 queue.async 無條件排入，60fps
        // 下佇列會累積舊幀、幀齡越送越舊）。
        lock.lock()
        if submitBusy { lock.unlock(); return }
        submitBusy = true
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.submitBusy = false
                self.lock.unlock()
            }
            self.ensureConnected()
            guard let t = self.task, !self.sending else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastSendUptime >= 1.0 / 60.0 else { return }
            self.lastSendUptime = now
            self.sending = true
            self.seq += 1
            let seq = self.seq
            let w = CVPixelBufferGetWidth(buffer)
            let h = CVPixelBufferGetHeight(buffer)
            let img = CIImage(cvPixelBuffer: buffer)
            guard let jpeg = self.ci.jpegRepresentation(
                    of: img,
                    colorSpace: CGColorSpaceCreateDeviceRGB(),
                    options: [kCGImageDestinationLossyCompressionQuality
                              as CIImageRepresentationOption: 0.5])
            else { self.sending = false; return }
            let meta: [String: Any] = [
                "seq": seq,
                "capture_pts_ms": Int64(
                    Date().timeIntervalSince1970 * 1000),
                "tilt_deg": min(90, max(0, tiltDeg)),
                "phone_height_m": phoneHeightM,
                "focal_px": focalPx,
                "width": w, "height": h,
            ]
            guard let metaData = try? JSONSerialization.data(
                    withJSONObject: meta) else {
                self.sending = false; return
            }
            var msg = Data()
            var lenBE = UInt32(metaData.count).bigEndian
            withUnsafeBytes(of: &lenBE) { msg.append(contentsOf: $0) }
            msg.append(metaData)
            msg.append(jpeg)
            t.send(.data(msg)) { [weak self] err in
                self?.queue.async {
                    self?.sending = false
                    if err != nil {
                        self?.task?.cancel(with: .abnormalClosure,
                                           reason: nil)
                        self?.task = nil
                        self?.reconnectAt =
                            ProcessInfo.processInfo.systemUptime + 2
                        self?.setStatus("雲端斷線（本地）",
                                        connected: false)
                    }
                }
            }
        }
    }
}
