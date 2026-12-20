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
/// 保留期限分兩流：非位置診斷行（bridge/hotupdate/死因等）
/// 與摘要欄位落盤只留 7 天，逾期自動清除（啟動還原、log
/// 寫入、面板開啟、匯出前都 prune 並落盤）；車路 map 行
/// （map/mapDrop/mapDropRecovered：狀態/最近邊/精度/朝向
/// 與時間，序列可推移動軌跡）、roadSummary 與 map drop
/// 計數純記憶體、絕不進落盤 snapshot，僅供當次 session
/// 面板/匯出，App 重啟即消失。使用者也可在診斷面板按
/// 「清除 log」立即全清（含快照檔與記憶體 map 部分）。
/// OSLog 只記失敗事件（落盤/清除失敗），不逐行複寫診斷
/// 行，清除承諾對所有診斷行成立（系統 log 不留副本）。
/// 無時間戳/時間異常（未來逾 1 小時）的行 fail-closed 直接丟。
@MainActor
final class WebDiagnostics: ObservableObject {
    static let shared = WebDiagnostics()

    /// 落盤診斷 log 保留期限（秒）：7 天。僅非位置診斷行與
    /// 摘要欄位；map 行純記憶體不落盤（見檔頭）。
    static let logRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    /// 未來時間容忍（秒）：牆鐘小幅校正不誤刪；逾此視為
    /// 時鐘異常/竄改，fail-closed 丟棄，避免 TTL 被無限延長。
    private static let futureToleranceSeconds: TimeInterval = 60 * 60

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
        /// 快照落盤時刻（epoch 秒），摘要欄位 TTL 依據；
        /// 舊版快照無此欄，改以最新一行時間戳推定，
        /// 推不出（無可解析行）整份視為逾期清除。
        var savedAtEpoch: Double? = nil
        /// 舊版曾落盤的 road 摘要/drop 累計：僅保留解碼相容，
        /// 還原時不採用並同步改寫快照清除；新寫入一律 nil，
        /// map 診斷純記憶體（見檔頭）。
        var roadSummary: String? = nil
        var mapDropCounts: [String: Int]? = nil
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

    /// 落盤流：非位置診斷行（7 天 TTL）。
    @Published private(set) var lines: [String] = []
    /// 記憶體流：車路 map 診斷行，絕不落盤、重啟即消失；
    /// 面板/匯出與 lines 依時間戳合併顯示。
    @Published private(set) var mapLines: [String] = []
    /// 最近一次 clearAll 失敗訊息（成功/nil）；供 UI 浮現
    /// 清除失敗，不吞錯。範圍僅 App snapshot，不含系統 log。
    @Published private(set) var clearError: String?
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
        // 一眼可分。分隔行走節流寫：5s 內又崩潰時舊快照原封
        // 不動，下次重啟再加分隔即可，不遺失任何舊行；但舊版
        // 快照若含 map 行/roadSummary/drop 計數，須同步改寫
        // 清除（map 純記憶體承諾對舊檔亦成立）。
        guard let snapshot = Self.loadSnapshot() else { return }
        // TTL：整份快照（含摘要欄位）逾期/時間異常即刪檔
        // 不還原；未逾期再逐行 prune 逾期行。
        let now = Date()
        let savedAt = snapshot.savedAtEpoch.map(
            Date.init(timeIntervalSince1970:))
            ?? snapshot.lines.compactMap {
                Self.lineDate($0, formatter: formatter) }.max()
        guard let savedAt, !Self.isExpired(savedAt, now: now)
        else {
            _ = Self.deleteSnapshotFile()
            return
        }
        lastCause = snapshot.lastCause
        contentRuleError = snapshot.contentRuleError
        documentURL = snapshot.documentURL
        readyState = snapshot.readyState
        ackState = snapshot.ackState
        hotUpdateState = snapshot.hotUpdateState
        // map 部分不還原：舊版落盤的 map 行/摘要/計數一律
        // 丟棄（重啟即消失），下方同步改寫快照把它們清掉。
        let legacyMapPurged = snapshot.roadSummary != nil
            || !(snapshot.mapDropCounts ?? [:]).isEmpty
            || snapshot.lines.contains {
                Self.isMapLine($0) }
        droppedLines = snapshot.droppedLines
        lines = snapshot.lines.filter { !Self.isMapLine($0) }
        snapshotSavedAt = savedAt
        _ = pruneExpiredLines(now: now)
        trim()
        let restoredCount = lines.count
        // 分隔行已介入，去重狀態重置：與重啟前相同的第一行
        // 不可被誤判為連續重複而吞掉。
        lastMessage = ""
        repeatCount = 0
        lastMapMessage = ""
        mapRepeatCount = 0
        lines.append(
            "[\(formatter.string(from: Date()))] --- App 重啟，還原上次診斷 log（\(restoredCount) 行）---")
        trim()
        exportDirty = true
        if legacyMapPurged {
            persistNow()
        } else {
            schedulePersist()
        }
    }

    private var droppedLines = 0
    private var mapDroppedLines = 0
    private var cachedExport: String?
    private var exportDirty = true
    private var lastMessage = ""
    private var repeatCount = 0
    private var lastMapMessage = ""
    private var mapRepeatCount = 0
    /// 目錄建立＋排除備份旗標只設一次（perf）；寫入失敗時
    /// 重置，下次落盤重設（目錄被外部刪掉可自癒）。
    private var snapshotDirectoryPrepared = false
    private var pendingPersistTask: Task<Void, Never>?
    private var lastPruneAt: Date?
    /// 最近一次落盤/還原的快照時刻：摘要欄位 TTL 依據
    /// （App 長時間運行不重啟，摘要也不能留逾 7 天）。
    private var snapshotSavedAt: Date?
    // 第29項 road 診斷（純記憶體，絕不落盤）：最新結構化
    // map 行（export 摘要，不 Published 避免 1Hz cacheAge
    // 更新洗畫面）與 consumer drop 累計/目前 drop 原因
    // （轉換才 log 進 mapLines）。
    private var roadSummary: String?
    private var mapDropCounts: [String: Int] = [:]
    private var mapDropActive: [String: String] = [:]
    private var lastMapDropLogAt: [String: Date] = [:]

    /// 行首 "[yyyy-MM-dd HH:mm:ss.SSS] " 時間戳解析；
    /// 無/壞時間戳回 nil（prune 時 fail-closed 丟棄）。
    private static func lineDate(
        _ line: String, formatter: DateFormatter) -> Date? {
        guard line.hasPrefix("["),
              let close = line.firstIndex(of: "]")
        else { return nil }
        return formatter.date(from: String(
            line[line.index(after: line.startIndex)..<close]))
    }

    private static func isExpired(_ date: Date, now: Date) -> Bool {
        now.timeIntervalSince(date) > logRetentionSeconds
            || date.timeIntervalSince(now) > futureToleranceSeconds
    }

    /// 車路 map 診斷行判定（訊息本體，無時間戳）：固定前綴
    /// map v=（RoadAhead.mapLogLine）/mapDrop /mapDropRecovered 。
    /// 此類行含狀態/最近邊/精度/朝向，序列可推軌跡，一律
    /// 走記憶體流不落盤。
    private static func isMapMessage(_ message: String) -> Bool {
        message.hasPrefix("map v=")
            || message.hasPrefix("mapDrop ")
            || message.hasPrefix("mapDropRecovered ")
    }

    /// 帶時間戳的完整行版判定（舊快照還原過濾用）。
    private static func isMapLine(_ line: String) -> Bool {
        guard line.hasPrefix("["),
              let close = line.firstIndex(of: "]")
        else { return isMapMessage(line) }
        let body = line[line.index(after: close)...]
            .drop(while: { $0 == " " })
        return isMapMessage(String(body))
    }

    /// 刪快照檔，回傳是否確認不存在（清除失敗須浮現，
    /// 不可 try? 吞掉）；URL 取不到視為失敗（無法確認）。
    @discardableResult
    private static func deleteSnapshotFile() -> Bool {
        guard let url = snapshotFileURL else { return false }
        if !FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            return false
        }
        return !FileManager.default.fileExists(atPath: url.path)
    }

    /// 逐行清除逾期/無時間戳行，回傳「落盤流」清除數
    /// （含摘要欄位逾期重置計 1）；map 記憶體流同步 prune
    /// 但不計入、不觸發落盤。只改記憶體，落盤由呼叫端
    /// 決定（log 走節流、匯出/面板/啟動走同步）。
    @discardableResult
    private func pruneExpiredLines(now: Date) -> Int {
        lastPruneAt = now
        let before = lines.count
        lines.removeAll { line in
            guard let date = Self.lineDate(
                line, formatter: formatter)
            else { return true }
            return Self.isExpired(date, now: now)
        }
        var removed = before - lines.count
        if removed > 0 {
            droppedLines += removed
            exportDirty = true
        }
        // map 記憶體行同 TTL prune（長 session 不留逾 7 天
        // 軌跡序列），但不落盤、不計入回傳值。
        let mapBefore = mapLines.count
        mapLines.removeAll { line in
            guard let date = Self.lineDate(
                line, formatter: formatter)
            else { return true }
            return Self.isExpired(date, now: now)
        }
        if mapLines.count < mapBefore {
            mapDroppedLines += mapBefore - mapLines.count
            exportDirty = true
        }
        // 快照整體逾期（7 天無新 log）：摘要欄位一併重置，
        // 不留逾期的死因/document URL 等欄位。
        if let savedAt = snapshotSavedAt,
           Self.isExpired(savedAt, now: now) {
            snapshotSavedAt = nil
            lastCause = "（尚無）"
            contentRuleError = "（尚無）"
            documentURL = "（尚無）"
            readyState = "未 ready"
            ackState = "未 ack"
            hotUpdateState = "（尚無）"
            clearMapDiagnostics()
            exportDirty = true
            // 摘要重置也要落盤，否則舊摘要留在快照檔。
            removed += 1
        }
        return removed
    }

    /// 面板開啟時呼叫：逾期行立即清並同步落盤，
    /// 不等下一行 log 才清（App 長時間開著也生效）。
    func pruneExpired() {
        if pruneExpiredLines(now: Date()) > 0 {
            persistNow()
        }
    }

    /// 只清記憶體 map 診斷（mapLines/roadSummary/drop 計數
    /// 與去重狀態）。關閉車路不清此處（保留當次 session
    /// 證據供匯出）；「清除 log」經 clearAll 一併清。
    /// 不觸發落盤（map 本就不落盤）。
    func clearMapDiagnostics() {
        mapLines = []
        roadSummary = nil
        mapDropCounts = [:]
        mapDropActive = [:]
        lastMapDropLogAt = [:]
        mapDroppedLines = 0
        lastMapMessage = ""
        mapRepeatCount = 0
        cachedExport = nil
        exportDirty = true
    }

    /// 使用者立即清除：log 行（含記憶體 map 部分）、摘要
    /// 欄位、去重/計數全重置，取消待寫節流任務並刪快照檔，
    /// 清完崩潰也不復活舊行。回傳快照檔是否確認刪除；
    /// 失敗同時寫入 clearError 供 UI 浮現（不吞錯）。
    /// 範圍僅 App snapshot；OSLog 無逐行副本（見檔頭）。
    @discardableResult
    func clearAll() -> Bool {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        lines = []
        lastCause = "（尚無）"
        contentRuleError = "（尚無）"
        documentURL = "（尚無）"
        readyState = "未 ready"
        ackState = "未 ack"
        hotUpdateState = "（尚無）"
        droppedLines = 0
        clearMapDiagnostics()
        lastMessage = ""
        repeatCount = 0
        cachedExport = nil
        exportDirty = true
        lastPruneAt = Date()
        snapshotSavedAt = nil
        let deleted = Self.deleteSnapshotFile()
        if deleted {
            clearError = nil
        } else {
            clearError = "診斷快照清除失敗，舊 log 可能於"
                + "重啟還原，請再試一次"
            logger.error("診斷快照清除失敗，舊 log 可能於重啟還原")
        }
        return deleted
    }

    private static func loadSnapshot() -> Snapshot? {
        guard let url = snapshotFileURL,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(
                  Snapshot.self, from: data),
              snapshot.version == 1
        else { return nil }
        return snapshot
    }

    /// log 節流寫：5s 內的連續事件合併成一次落盤，
    /// 刷屏不逐行打磁碟；死因類事件改走 persistNow 同步寫。
    /// 維持同步寫（不改非同步：clearAll/prune 與在途寫
    /// 競態會復活已清 log，隱私回歸更嚴重）。
    private func schedulePersist() {
        guard pendingPersistTask == nil else { return }
        pendingPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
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
        guard let fileURL = Self.snapshotFileURL else { return }
        snapshotSavedAt = Date()
        let snapshot = Snapshot(
            lines: lines,
            lastCause: lastCause,
            contentRuleError: contentRuleError,
            documentURL: documentURL,
            readyState: readyState,
            ackState: ackState,
            hotUpdateState: hotUpdateState,
            droppedLines: droppedLines,
            savedAtEpoch: Date().timeIntervalSince1970,
            // map 診斷純記憶體：snapshot 永遠不帶
            // roadSummary/mapDropCounts（lines 亦只含
            // 非 map 行，map 行在 mapLines）。
            roadSummary: nil,
            mapDropCounts: nil)
        do {
            if !snapshotDirectoryPrepared {
                var directory = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.protectionKey:
                        FileProtectionType.completeUntilFirstUserAuthentication])
                // 排除備份旗標設在目錄上只設一次（涵蓋其
                // 內容；atomic 換檔的新檔同在目錄內）。
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? directory.setResourceValues(values)
                snapshotDirectoryPrepared = true
            }
            let data = try JSONEncoder().encode(snapshot)
            try data.write(
                to: fileURL,
                options: [.atomic,
                          .completeFileProtectionUntilFirstUserAuthentication])
            // 落盤成功即快照只剩清除後內容，先前清除
            // 失敗訊息不再成立。
            clearError = nil
        } catch {
            // 下次落盤重建目錄/重設旗標（自癒）。
            snapshotDirectoryPrepared = false
            logger.error(
                "診斷快照寫入失敗：\(error.localizedDescription, privacy: .private)")
        }
    }

    func log(_ message: String) {
        // TTL 自動清：至多每 60 秒逐行 prune 一次（刷屏去重
        // 路徑不逐次解析時間戳）；落盤流清掉的行靠下方
        // schedulePersist 落盤（map 行不觸發落盤，見下）。
        let now = Date()
        let pruned = (lastPruneAt.map {
            now.timeIntervalSince($0) >= 60 } ?? true)
            ? pruneExpiredLines(now: now) : 0
        // 去重連續重複行（刷屏不洗掉死因）、單行截斷、
        // 換行壓平防偽造 log 行。不逐行寫 OSLog（清除
        // 承諾對所有診斷行成立，系統 log 不留副本）。
        // 上限 640：第29項結構化 map 行最長約 590 字
        // （queryDetail 寬度來源計數＋trig miss 計數），
        // 舊 400 會截掉尾端 trig 欄位。
        let flat = String(message
            .replacingOccurrences(of: "\n", with: " ")
            .prefix(640))
        // 車路 map 行走記憶體流：不落盤、不觸發落盤寫入、
        // 去重狀態與落盤流分開（互不吞行）。
        if Self.isMapMessage(flat) {
            if flat == lastMapMessage {
                mapRepeatCount += 1
                if mapRepeatCount == 2
                    || mapRepeatCount % 50 == 0 {
                    mapLines.append(
                        "[\(formatter.string(from: Date()))] （上行重複 \(mapRepeatCount) 次）")
                    trimMap()
                    exportDirty = true
                }
                return
            }
            lastMapMessage = flat
            mapRepeatCount = 1
            exportDirty = true
            mapLines.append(
                "[\(formatter.string(from: Date()))] \(flat)")
            trimMap()
            return
        }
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
            } else if pruned > 0 {
                // 本次只清了逾期行、沒加新行：仍須落盤，
                // 否則快照檔裡的逾期行還在。
                schedulePersist()
            }
            return
        }
        lastMessage = flat
        repeatCount = 1
        exportDirty = true
        lines.append("[\(formatter.string(from: Date()))] \(flat)")
        trim()
        schedulePersist()
    }

    private func trim() {
        if lines.count > maxLines {
            droppedLines += lines.count - maxLines
            lines.removeFirst(lines.count - maxLines)
        }
    }

    private func trimMap() {
        if mapLines.count > maxLines {
            mapDroppedLines += mapLines.count - maxLines
            mapLines.removeFirst(mapLines.count - maxLines)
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

    /// 第29項：更新 road 摘要（最新 mapLogLine）。
    /// 純記憶體：只失效匯出快取、不 log、不落盤、不觸發
    /// 落盤寫入（cacheAge 每秒變）；重啟即消失。
    func setRoadSummary(_ line: String) {
        guard roadSummary != line else { return }
        roadSummary = line
        exportDirty = true
    }

    /// 第29項：consumer drop 計數＋轉換 log。下游
    /// （DTO/PiP/publish/mailbox/watermark 等）丟棄
    /// road 資料不再沉默：累計進 export 摘要，原因
    /// 轉換時記一行 mapDrop（同 consumer 10 秒內
    /// 至多一行，計數不因此遺失）。token 空白壓平。
    func noteMapDrop(consumer: String, reason: String,
                     count: Int = 1) {
        guard count > 0 else { return }
        let c = consumer.replacingOccurrences(
            of: " ", with: "_")
        let r = reason.replacingOccurrences(
            of: " ", with: "_")
        let key = "\(c):\(r)"
        mapDropCounts[key, default: 0] += count
        exportDirty = true
        guard mapDropActive[c] != r else { return }
        mapDropActive[c] = r
        let now = Date()
        if let last = lastMapDropLogAt[c],
           now.timeIntervalSince(last) < 10 { return }
        lastMapDropLogAt[c] = now
        log("mapDrop consumer=\(c) reason=\(r)"
            + " total=\(mapDropCounts[key] ?? count)")
    }

    /// 第29項：狀態型 consumer（DTO/PiP）恢復正常
    /// （不再 drop）時記一行恢復並清 active，下次
    /// 再 drop 重新 log；非狀態型 consumer 不呼叫。
    func noteMapConsumerOK(consumer: String) {
        let c = consumer.replacingOccurrences(
            of: " ", with: "_")
        guard let r = mapDropActive[c] else { return }
        mapDropActive[c] = nil
        log("mapDropRecovered consumer=\(c) reason=\(r)"
            + " total=\(mapDropCounts["\(c):\(r)"] ?? 0)")
    }

    /// export 用 drop 摘要：固定排序 k=n 串接。
    private var mapDropSummary: String {
        mapDropCounts.isEmpty ? "無"
            : mapDropCounts.keys.sorted().map {
                "\($0)=\(mapDropCounts[$0] ?? 0)"
            }.joined(separator: ", ")
    }

    /// 複製/分享用全文：摘要在前、事件 log 在後。
    /// 匯出前強制 prune：逾期行不進複製/分享內容，
    /// 清除結果同步落盤（快取匯出含逾期行亦失效）。
    func exportText() -> String {
        if pruneExpiredLines(now: Date()) > 0 {
            persistNow()
        }
        if !exportDirty, let cachedExport { return cachedExport }
        defer { exportDirty = false }
        var out = """
        行人障礙警告 WebUI 診斷 log
        App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")) iOS: \(UIDevice.current.systemVersion)
        保留期限: 非車路診斷 7 天落盤（逾期自動清除）；車路 map 診斷僅記憶體、不落盤，重啟即消失；皆可於診斷面板立即清除
        已淘汰舊行: \(droppedLines + mapDroppedLines)
        DeadBridgeCause: \(lastCause)
        content rule 錯誤: \(contentRuleError)
        document URL: \(documentURL)
        ready 狀態: \(readyState)
        ack 狀態: \(ackState)
        熱更新: \(hotUpdateState)
        前方車路摘要: \(roadSummary ?? "（尚無）")
        map consumer drops: \(mapDropSummary)
        ---
        """
        // 落盤流＋記憶體 map 流依時間戳合併（固定寬度
        // 時間戳，字典序即時序；同刻維持原相對序）。
        out += "\n" + (lines + mapLines)
            .sorted().joined(separator: "\n")
        cachedExport = out
        return out
    }
}
