import Foundation
import Combine
import OSLog
import UIKit

/// WebUI 橋接診斷 log：真機「介面未就緒」時原生備援畫面直接顯示
/// 死因（DeadBridgeCause）、content rule 錯誤、document URL、
/// ready/ack 狀態，並可複製/分享整份 log 回報定位。
/// 只記橋接事件，不記快照內容/障礙資料；document URL 含 App
/// container 路徑（使用者主動複製/分享才外流）。
@MainActor
final class WebDiagnostics: ObservableObject {
    static let shared = WebDiagnostics()

    @Published private(set) var lines: [String] = []
    @Published private(set) var lastCause = "（尚無）"
    @Published private(set) var contentRuleError = "（尚無）"
    @Published private(set) var documentURL = "（尚無）"
    @Published private(set) var readyState = "未 ready"
    @Published private(set) var ackState = "未 ack"
    @Published private(set) var hotUpdateState = "（尚無）"

    private let logger = Logger(subsystem: "pedestrian.native",
                                category: "WebBridge")
    private let maxLines = 200
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private init() {}

    private var droppedLines = 0
    private var cachedExport: String?
    private var exportDirty = true
    private var lastMessage = ""
    private var repeatCount = 0

    func log(_ message: String) {
        // 去重連續重複行（導航取消刷屏不洗掉死因）、單行截斷、
        // 換行壓平防偽造 log 行；OSLog 用 private 不外流路徑。
        let flat = String(message
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(400))
        if flat == lastMessage {
            repeatCount += 1
            if repeatCount == 2 || repeatCount % 50 == 0 {
                lines.append(
                    "[\(formatter.string(from: Date()))] （上行重複 \(repeatCount) 次）")
                trim()
            }
            return
        }
        lastMessage = flat
        repeatCount = 1
        exportDirty = true
        lines.append("[\(formatter.string(from: Date()))] \(flat)")
        trim()
        logger.info("\(flat, privacy: .private)")
    }

    private func trim() {
        if lines.count > maxLines {
            droppedLines += lines.count - maxLines
            lines.removeFirst(lines.count - maxLines)
        }
    }

    func setCause(_ cause: String) {
        lastCause = cause
        log("DeadBridgeCause=\(cause)")
    }

    func setContentRuleError(_ error: String) {
        contentRuleError = error
        log("contentRuleError=\(error)")
    }

    func setDocumentURL(_ url: String) {
        documentURL = url
        log("documentURL=\(url)")
    }

    func setReady(_ state: String) {
        readyState = state
        log("ready=\(state)")
    }

    func setHotUpdate(_ state: String) {
        hotUpdateState = state
        exportDirty = true
        log("hotUpdate=\(state)")
    }

    func setAck(_ state: String) {
        ackState = state
        log("ack=\(state)")
    }

    /// 複製/分享用全文：摘要在前、事件 log 在後。
    func exportText() -> String {
        if !exportDirty, let cachedExport { return cachedExport }
        defer { exportDirty = false }
        var out = """
        行人障礙警告 WebUI 診斷 log
        App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")) iOS: \(UIDevice.current.systemVersion)
        已淘汰舊行: \(droppedLines)
        DeadBridgeCause: \(lastCause)
        content rule 錯誤: \(contentRuleError)
        document URL: \(documentURL)
        ready 狀態: \(readyState)
        ack 狀態: \(ackState)
        熱更新: \(hotUpdateState)
        ---
        """
        out += "\n" + lines.joined(separator: "\n")
        cachedExport = out
        return out
    }
}
