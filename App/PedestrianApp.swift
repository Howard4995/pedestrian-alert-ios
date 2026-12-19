import SwiftUI
import UIKit

/// 行人障礙物警告 — 原生殼入口。
/// 自用優先（p12 / Ad Hoc / TestFlight 內部）。
///
/// PiP 暫停提示浮窗（運行時開關、預設關）：開啟時偵測中切
/// 背景，裝置支援時嘗試浮起「偵測已暫停」卡片（不保證
/// 浮起）；偵測/相機/警告照樣暫停、回前景不自動恢復，
/// 不是背景偵測。voip 背景模式只讓暫停卡片浮窗在背景
/// 存活，不是通話、也不是背景保護。
///
/// scenePhase 變化在此再備援一次停偵測與回前景收窗
/// （ContentView 未掛載/已拆除時仍不可在背景假裝保護中、
/// 回前景浮窗不可殘留）；與 ContentView 的處理重複呼叫
/// 是安全的——suspendFor* 以 isRunning 把關、先發暫停訊號
/// 再 stop，handleReturnToForeground 未偵測才解除武裝且
/// failed/dismissed 文案保留，第二次呼叫直接 no-op。
/// 遮罩/降級顯示由 ContentView 負責，本檔只保證停得下來、
/// 收得掉窗。
/// 熱更新狀態機 HotUpdateSession 由本檔以 @StateObject 持有
/// （單一真相，ContentView 重建不遺失/不雙份），ContentView
/// 只轉呼叫生命週期事件與顯示 statusText/reloadToken：
/// 啟動/回前景/停偵測且未偵測時才檢查與套用，偵測中與
/// 背景絕不切換介面或參數（已切槽 pending / 已暫存 staged
/// 皆停止且回前景後結算）。試啟動檢查在本檔 init 儘早
/// 呼叫（WebView resolve 前），健康確認由 session 在
/// 介面就緒後寫入。
@main
@MainActor   // WarningEngine 為 @MainActor，@StateObject 初始化須在主執行緒隔離內
struct PedestrianApp: App {
    @StateObject private var engine: WarningEngine
    @StateObject private var hotSession: HotUpdateSession
    @Environment(\.scenePhase) private var scenePhase

    /// 明確標註隔離的初始化：不依賴 @StateObject 預設值推論
    /// MainActor，WarningEngine 建立點的隔離一目了然，避免
    /// Swift 版本/推論變化時變成編譯風險。
    @MainActor
    init() {
        // 試啟動檢查儘早（body/WebView 建立前）：未確認次數
        // 超限在此自動回退，壞包不進介面載入。session 內
        // once 把關並保存結果文案，ContentView onAppear
        // 備援呼叫不重計。
        let session = HotUpdateSession()
        session.beginLaunchTrialCheckEarly()
        _hotSession = StateObject(wrappedValue: session)
        _engine = StateObject(wrappedValue: WarningEngine())
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .environmentObject(hotSession)
        }
        .onChange(of: scenePhase) { _, phase in
            // 本 closure 在 @MainActor App 內，engine 存取同隔離。
            switch phase {
            case .inactive:
                engine.suspendForInactive()
            case .background:
                engine.suspendForBackground()
            case .active:
                // 回前景收起 PiP 浮窗/解除武裝（不依賴
                // ContentView 是否掛載；偵測仍在跑的短暫
                // inactive 例外由 engine 內把關）；不自動
                // 恢復偵測，由使用者重新啟動。
                engine.handleReturnToForeground()
            @unknown default:
                engine.suspendForBackground()
            }
            if phase != .active {
                // 備援關閉切槽閘門（ContentView 未掛載時亦然）；
                // 回前景由 session 依 isRunning 精確同步，
                // 本檔不搶先開啟。
                HotUpdater.setDetectingActive(true)
                // 不在前景即恢復自動熄屏；前景偵測中的停用由
                // ContentView 依 isRunning 同步，本檔不搶先停用。
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }
}
