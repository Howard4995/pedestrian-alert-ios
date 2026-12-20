import Foundation

// CI harness 專用 stub（P0-8）：Sources/HotUpdate.swift 以
// WebDiagnostics.shared.log(...) 同步寫診斷 log（同 module），
// 但真實 Sources/WebDiagnostics.swift import UIKit/Combine/OSLog
// 並 conform ObservableObject，無法與 HotUpdate.swift 一起以
// macOS CLI swiftc 編譯（canonical 向量與狀態機 harness 皆然）。
// 本 stub 只提供 HotUpdate 實際用到的介面形狀：
// @MainActor final class、static let shared、func log(_:)。
// 僅供 ci/ harness 連結，絕不進 App target（project.yml 只收
// Sources/；ci/static_checks.py 斷言 stub 不被 project 引用、
// 真實 WebDiagnostics.swift 仍存在）。若 HotUpdate 日後用到
// WebDiagnostics 其他介面，本 stub 會在 CI 編譯大聲失敗，
// 屆時補齊 stub 介面，不可拿掉 harness 讓契約默默失效。
@MainActor
final class WebDiagnostics {
    static let shared = WebDiagnostics()

    /// 已記錄行（harness 可檢視；真實版另有去重/上限/OSLog，
    /// 狀態機契約不依賴那些行為，故 stub 不模仿）。
    private(set) var lines: [String] = []

    private init() {}

    func log(_ message: String) {
        lines.append(message)
    }

    // 第29項 road 診斷介面形狀（真實版另有計數/摘要/
    // 轉換 log；stub 只收行供 harness 檢視）。
    func setRoadSummary(_ line: String) {
        lines.append(line)
    }

    func noteMapDrop(consumer: String, reason: String,
                     count: Int = 1) {
        lines.append(
            "mapDrop consumer=\(consumer) reason=\(reason)")
    }

    func noteMapConsumerOK(consumer: String) {
        lines.append("mapDropRecovered consumer=\(consumer)")
    }
}
