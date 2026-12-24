import Foundation
import os.signpost

/// v1.90 signpost 量測（Howard：先量再砍）。
/// os_signpost 供 Instruments；同時每項保留近 120 筆、且只取
/// 5 秒內的新鮮樣本算 p95（不算 p50），膠囊第三行顯示 p95 ms，
/// 真機直接讀數，不猜佔比。逾 5 秒的樣本丟棄；某項無足夠
/// （≥5 筆）新鮮樣本時該項顯示 —，不拿舊值充數。
/// 開銷說明（與實作一致）：每筆量測在呼叫端路徑上含兩次
/// os_signpost、兩次 systemUptime、String(describing:) 與
/// 上鎖的 ring buffer O(1) 寫入；計時區間本身排除 begin/end
/// signpost 與 record（見 measure/stop 邊界），但這些開銷
/// 非零且未在真機量化，不宣稱微秒級。
enum PerfSignpost {
    static let log = OSLog(subsystem: "com.howard.pedestrian",
                           category: "perf")

    /// 樣本新鮮期限（秒）：逾此齡的樣本丟棄，不進 p95。
    private static let maxSampleAge: TimeInterval = 5.0
    /// p95 最少新鮮樣本數，不足顯示 —。
    private static let minSamples = 5

    private struct Sample {
        let ms: Double
        let at: TimeInterval  // 完成時刻（systemUptime）
    }

    /// 固定容量 ring buffer：寫入只覆寫最舊槽位，O(1)，
    /// 不做 removeFirst 的 O(n) 搬移。reference type 使
    /// 字典內原地修改不觸發陣列 copy-on-write 複製。
    /// 所有存取都在 PerfSignpost.lock 保護下。
    private final class SampleRing {
        static let capacity = 120
        private var storage: [Sample?] =
            Array(repeating: nil, count: SampleRing.capacity)
        private var next = 0

        func append(_ sample: Sample) {
            storage[next] = sample
            next = (next + 1) % Self.capacity
        }

        /// 回傳新鮮樣本的 ms 與其中最舊的完成時刻，
        /// 並把逾齡槽位清掉（丟棄，不再參與統計）。
        func fresh(now: TimeInterval, maxAge: TimeInterval)
            -> (values: [Double], oldestAt: TimeInterval?) {
            var values: [Double] = []
            values.reserveCapacity(Self.capacity)
            var oldestAt: TimeInterval? = nil
            for i in storage.indices {
                guard let s = storage[i] else { continue }
                if now - s.at > maxAge {
                    storage[i] = nil
                } else {
                    values.append(s.ms)
                    if oldestAt == nil || s.at < oldestAt! {
                        oldestAt = s.at
                    }
                }
            }
            return (values, oldestAt)
        }
    }

    private static let lock = NSLock()
    private static var samples: [String: SampleRing] = [:]
    private static var cachedLine: String? = nil
    private static var cachedUntil: TimeInterval = 0

    /// 固定顯示順序與短標籤（膠囊第三行）。
    static let order: [(key: String, label: String)] = [
        ("cloudDecode", "解"),   // zlib inflate（v1.91 起無 base64）
        ("cloudCluster", "聚"),  // 警告聚類掃全尺寸柵格
        ("payloadEncode", "包"), // JSON encode payload
        ("metalDraw", "雷"),     // Metal drawMain CPU
        ("detector", "偵"),      // YOLO letterbox+推論+後處理
        ("vtEncode", "編"),      // scaledNV12 + VT 同步提交
        ("vtCallback", "回"),    // VT callback annexB + sendFrame
    ]

    // 計時邊界（measure 與 start/stop 一致）：起點在 begin
    // signpost 之後取，終點在 end signpost 與 record 之前取；
    // 即量到的只有 body 本身，signpost/record 開銷不計入 ms。
    @inline(__always)
    static func measure<T>(_ name: StaticString,
                           _ body: () throws -> T) rethrows -> T {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        let t0 = ProcessInfo.processInfo.systemUptime
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            os_signpost(.end, log: log, name: name, signpostID: id)
            record(String(describing: name),
                   ms: (end - t0) * 1000, at: end)
        }
        return try body()
    }

    static func start(_ name: StaticString)
        -> (OSSignpostID, TimeInterval) {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        return (id, ProcessInfo.processInfo.systemUptime)
    }

    static func stop(_ name: StaticString,
                     _ token: (OSSignpostID, TimeInterval)) {
        // 先取終點再發 end signpost，與 measure 同邊界；
        // 舊寫法先 end 後取時，ms 會多含 end signpost 開銷。
        let end = ProcessInfo.processInfo.systemUptime
        os_signpost(.end, log: log, name: name,
                    signpostID: token.0)
        record(String(describing: name),
               ms: (end - token.1) * 1000, at: end)
    }

    static func record(_ key: String, ms: Double) {
        record(key, ms: ms,
               at: ProcessInfo.processInfo.systemUptime)
    }

    private static func record(_ key: String, ms: Double,
                               at: TimeInterval) {
        guard ms.isFinite, ms >= 0 else { return }
        lock.lock()
        if let ring = samples[key] {
            ring.append(Sample(ms: ms, at: at))
        } else {
            let ring = SampleRing()
            ring.append(Sample(ms: ms, at: at))
            samples[key] = ring
        }
        lock.unlock()
    }

    /// nearest-rank p95：rank = ceil(0.95 × n)（1-based），
    /// 索引 = rank − 1。用整數運算 ceil(95n/100) 避開浮點誤差。
    /// 例 n=20 → rank 19 → 索引 18（舊 Int(n×0.95)=19 偏高一格）；
    /// n=120 → rank 114 → 索引 113。
    private static func percentile95(_ values: [Double]) -> Double? {
        guard values.count >= minSamples else { return nil }
        let s = values.sorted()
        let rank = (95 * s.count + 99) / 100
        return s[min(max(rank - 1, 0), s.count - 1)]
    }

    /// 只用 5 秒內新鮮樣本的 p95；無足夠新鮮樣本回 nil。
    static func p95(_ key: String) -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let fresh = samples[key]?.fresh(now: now,
                                       maxAge: maxSampleAge)
        lock.unlock()
        return percentile95(fresh?.values ?? [])
    }

    /// 膠囊第三行（快取至多 1 秒，避免每包重算排序；且快取
    /// 不超過最舊新鮮樣本的 5 秒期限，逾齡即重算）：
    /// 例「解1.2 聚0.8 包2.1 雷3.4 偵5.6 編0.3ms」皆 p95。
    /// 標籤間以不換行空格（U+00A0）分隔：視覺有間隔，
    /// 又不給膠囊折行機會，避免折成兩行壓住雷達。
    /// 無足夠新鮮樣本的項目顯示 —，不假造；全無則回 nil。
    static func capsuleLine() -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let c = cachedLine, now < cachedUntil {
            lock.unlock()
            return c
        }
        var freshByKey: [(values: [Double],
                           oldestAt: TimeInterval?)] = []
        freshByKey.reserveCapacity(order.count)
        for (key, _) in order {
            freshByKey.append(
                samples[key]?.fresh(now: now,
                                    maxAge: maxSampleAge)
                    ?? (values: [], oldestAt: nil))
        }
        lock.unlock()

        var parts: [String] = []
        var any = false
        var oldestFreshAt: TimeInterval? = nil
        for (i, entry) in order.enumerated() {
            if let v = percentile95(freshByKey[i].values) {
                any = true
                parts.append(entry.label
                             + String(format: "%.1f", v))
            } else {
                parts.append(entry.label + "—")
            }
            if let o = freshByKey[i].oldestAt,
               oldestFreshAt == nil || o < oldestFreshAt! {
                oldestFreshAt = o
            }
        }
        guard any else {
            lock.lock()
            cachedLine = nil
            cachedUntil = 0
            lock.unlock()
            return nil
        }
        let line = parts.joined(separator: "\u{00A0}") + "ms"
        // 快取上限 1 秒，且不越過最舊新鮮樣本逾齡時刻。
        var until = now + 1.0
        if let o = oldestFreshAt {
            until = min(until, o + maxSampleAge)
        }
        lock.lock()
        cachedLine = line
        cachedUntil = until
        lock.unlock()
        return line
    }
}
