import Foundation
import os.signpost

/// v1.90 signpost 量測（Howard：先量再砍）。
/// os_signpost 供 Instruments；同時保留近 120 筆 p50/p95，
/// 膠囊第三行顯示 p95 ms，真機直接讀數，不猜佔比。
/// 量測本身只做單調時鐘差＋陣列 append，開銷微秒級。
enum PerfSignpost {
    static let log = OSLog(subsystem: "com.howard.pedestrian",
                           category: "perf")

    private static let lock = NSLock()
    private static var samples: [String: [Double]] = [:]
    private static var cachedLine: String? = nil
    private static var cachedAt: TimeInterval = 0

    /// 固定顯示順序與短標籤（膠囊第三行）。
    static let order: [(key: String, label: String)] = [
        ("cloudDecode", "解"),   // zlib inflate + base64
        ("cloudCluster", "聚"),  // 警告聚類掃全尺寸柵格
        ("payloadEncode", "包"), // JSON encode payload
        ("metalDraw", "雷"),     // Metal drawMain CPU
        ("detector", "偵"),      // YOLO letterbox+推論+後處理
        ("vtEncode", "編"),      // VTCompressionSessionEncodeFrame 呼叫
    ]

    @inline(__always)
    static func measure<T>(_ name: StaticString,
                           _ body: () throws -> T) rethrows -> T {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        let t0 = ProcessInfo.processInfo.systemUptime
        defer {
            let ms = (ProcessInfo.processInfo.systemUptime - t0) * 1000
            os_signpost(.end, log: log, name: name, signpostID: id)
            record(String(describing: name), ms: ms)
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
        os_signpost(.end, log: log, name: name,
                    signpostID: token.0)
        record(String(describing: name),
               ms: (ProcessInfo.processInfo.systemUptime
                    - token.1) * 1000)
    }

    static func record(_ key: String, ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        lock.lock()
        var arr = samples[key] ?? []
        arr.append(ms)
        if arr.count > 120 { arr.removeFirst(arr.count - 120) }
        samples[key] = arr
        lock.unlock()
    }

    static func p95(_ key: String) -> Double? {
        lock.lock()
        let arr = samples[key] ?? []
        lock.unlock()
        guard arr.count >= 5 else { return nil }
        let s = arr.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * 0.95))]
    }

    /// 膠囊第三行（1Hz 快取，避免每包重算排序）：
    /// 例「解1.2 聚0.8 包2.1 雷3.4 偵5.6 編0.3ms」皆 p95。
    /// 無足夠樣本的項目顯示 —，不假造。
    static func capsuleLine() -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let c = cachedLine, now - cachedAt < 1.0 {
            lock.unlock()
            return c
        }
        lock.unlock()
        var parts: [String] = []
        var any = false
        for (key, label) in order {
            if let v = p95(key) {
                any = true
                parts.append(label + String(format: "%.1f", v))
            } else {
                parts.append(label + "—")
            }
        }
        guard any else { return nil }
        let line = parts.joined(separator: "") + "ms"
        lock.lock()
        cachedLine = line
        cachedAt = now
        lock.unlock()
        return line
    }
}
