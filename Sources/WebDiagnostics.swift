import Foundation
import Combine
import OSLog
import UIKit

/// WebUI 橋接診斷 log：真機「介面未就緒」時原生備援畫面直接顯示
/// 死因（DeadBridgeCause）、content rule 錯誤、document URL、
/// ready/ack 狀態，並可複製/分享整份 log 回報定位。
/// 只記橋接事件，不記快照內容/障礙資料；document URL 含 App
/// container 路徑（使用者主動複製/分享才外流）。
/// 快照持久化到 Application Support（atomic、排除備份、
/// completeUntilFirstUserAuthentication）：App 被殺/崩潰後重啟
/// 仍可還原上次死因與 log 供複製回報（P0-10）。
@MainActor
final class WebDiagnostics: ObservableObject {
    static let shared = WebDiagnostics()

    /// 持久化快照：畫面/匯出可見狀態的 Codable 鏡像。
    /// 去重計數不入快照（重啟分隔行後去重狀態本就重置）。
    private struct Snapshot: Codable {
        var version = 1
        var lines: [String]
        var lastCause: String
        var contentRuleError: String
        var documentURL: String
        var readyState: String
        var ackState: String
        var hotUpdateState: String
        var droppedLines: Int
    }

    private static var snapshotFileURL: URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false)
        else { return nil }
        return base
            .appending(path: "WebDiagnostics", directoryHint: .isDirectory)
            .appending(path: "diagnostics.json")
    }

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

    private init() {
        // 載入還原上次快照（無檔/損毀/版號不符一律當首次啟動，
        // 不擋啟動）；還原後加一行重啟分隔，舊 log 與本次事件
        // 一眼可分。分隔行走節流寫：0.5s 內又崩潰時舊快照原封
        // 不動，下次重啟再加分隔即可，不遺失任何舊行。
        guard let snapshot = Self.loadSnapshot() else { return }
        lastCause = snapshot.lastCause
        contentRuleError = snapshot.contentRuleError
        documentURL = snapshot.documentURL
        readyState = snapshot.readyState
        ackState = snapshot.ackState
        hotUpdateState = snapshot.hotUpdateState
        droppedLines = snapshot.droppedLines
            + max(0, snapshot.lines.count - maxLines)
        lines = Array(snapshot.lines.suffix(maxLines))
        let restoredCount = lines.count
        // 分隔行已介入，去重狀態重置：與重啟前相同的第一行
        // 不可被誤判為連續重複而吞掉。
        lastMessage = ""
        repeatCount = 0
        lines.append(
            "[\(formatter.string(from: Date()))] --- App 重啟，還原上次診斷 log（\(restoredCount) 行）---")
        trim()
        exportDirty = true
        schedulePersist()
    }

    private var droppedLines = 0
    private var cachedExport: String?
    private var exportDirty = true
    private var lastMessage = ""
    private var repeatCount = 0
    private var pendingPersistTask: Task<Void, Never>?

    private static func loadSnapshot() -> Snapshot? {
        guard let url = snapshotFileURL,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(
                  Snapshot.self, from: data),
              snapshot.version == 1
        else { return nil }
        return snapshot
    }

    /// log 節流寫：0.5s 內的連續事件合併成一次落盤，
    /// 刷屏不逐行打磁碟；死因類事件改走 persistNow 同步寫。
    private func schedulePersist() {
        guard pendingPersistTask == nil else { return }
        pendingPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingPersistTask = nil
            self.persistNow()
        }
    }

    /// 同步落盤（取消待寫的節流任務，避免舊排程重複寫）。
    /// 失敗只記 OSLog、不呼叫 log()，防遞迴與啟動期副作用。
    private func persistNow() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard var fileURL = Self.snapshotFileURL else { return }
        let snapshot = Snapshot(
            lines: lines,
            lastCause: lastCause,
            contentRuleError: contentRuleError,
            documentURL: documentURL,
            readyState: readyState,
            ackState: ackState,
            hotUpdateState: hotUpdateState,
            droppedLines: droppedLines)
        do {
            var directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey:
                    FileProtectionType.completeUntilFirstUserAuthentication])
            let data = try JSONEncoder().encode(snapshot)
            try data.write(
                to: fileURL,
                options: [.atomic,
                          .completeFileProtectionUntilFirstUserAuthentication])
            // atomic 換檔後新檔不保證繼承排除備份旗標，
            // 每次寫完對目錄與檔案重設。
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
            try? fileURL.setResourceValues(values)
        } catch {
            logger.error(
                "診斷快照寫入失敗：\(error.localizedDescription, privacy: .private)")
        }
    }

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
                // 去重摘要行也是新行：匯出快取失效並節流落盤，
                // 否則複製到的是缺摘要行的舊匯出。
                exportDirty = true
                schedulePersist()
            }
            return
        }
        lastMessage = flat
        repeatCount = 1
        exportDirty = true
        lines.append("[\(formatter.string(from: Date()))] \(flat)")
        trim()
        logger.info("\(flat, privacy: .private)")
        schedulePersist()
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
        // 死因是崩潰/被殺後最要還原的一筆：不等節流，同步落盤。
        persistNow()
    }

    func setContentRuleError(_ error: String) {
        contentRuleError = error
        log("contentRuleError=\(error)")
        // 同 setCause：content rule 錯誤同步落盤。
        persistNow()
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
