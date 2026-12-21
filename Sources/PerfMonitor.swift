import Darwin
import Foundation

/// 效能監測（Howard 2026-12-21）：CPU 佔用＋記憶體＋熱狀態，
/// 顯示於雷達左上 fps 膠囊第二行。display-only，永不進警告判定。
///
/// CPU：Mach task_threads 逐執行緒 thread_basic_info.cpu_usage
/// 加總（TH_USAGE_SCALE=1000 為單核 100%），除以核心數正規化
/// 0–100%（全機容量占比）。這是本 App 程序值，非全系統。
/// 記憶體：task_info TASK_VM_INFO phys_footprint（MB）。
/// GPU／ANE：iOS 無公開佔用率 API（Metal 無 utilization 查詢），
/// 不假造數字，payload gpuPercent 恆 null、JS 顯示「GPU —」。
/// 取樣節流 1Hz 快取，webPayload 10Hz 組包不重複掃執行緒。
enum PerfMonitor {
    struct Sample {
        var cpuPercent: Double?
        var memoryMB: Double?
        var thermalState: String
    }

    private static let lock = NSLock()
    private static var cached: Sample?
    private static var cachedAt: TimeInterval = 0

    static func sample(now: TimeInterval =
                       ProcessInfo.processInfo.systemUptime) -> Sample {
        lock.lock()
        defer { lock.unlock() }
        if let cached, now - cachedAt < 0.9 { return cached }
        let s = Sample(cpuPercent: cpuPercent(),
                       memoryMB: memoryMB(),
                       thermalState: thermalName())
        cached = s
        cachedAt = now
        return s
    }

    private static func thermalName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func cpuPercent() -> Double? {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count)
                == KERN_SUCCESS, let threads else { return nil }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: threads),
                          vm_size_t(count) * vm_size_t(
                            MemoryLayout<thread_t>.stride))
        }
        var total: Double = 0
        for i in 0..<Int(count) {
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(
                MemoryLayout<thread_basic_info>.stride
                / MemoryLayout<integer_t>.stride)
            let kr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self,
                                      capacity: Int(infoCount)) {
                    thread_info(threads[i], thread_flavor_t(
                        THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            if kr == KERN_SUCCESS,
               (info.flags & 0x1) == 0 { // TH_FLAGS_IDLE 除外
                total += Double(info.cpu_usage)
            }
            mach_port_deallocate(mach_task_self_, threads[i])
        }
        let cores = max(1, ProcessInfo.processInfo
            .activeProcessorCount)
        // cpu_usage 1000 = 單核 100%；正規化全機 0–100%。
        return min(100, max(0, total / 10.0 / Double(cores)))
    }

    private static func memoryMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride
            / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self,
                                  capacity: Int(count)) {
                task_info(mach_task_self_,
                          task_flavor_t(TASK_VM_INFO),
                          $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576.0
    }
}
