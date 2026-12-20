import SwiftUI
import UIKit

/// 行人障礙物警告 — 原生殼入口。
/// 自用優先（p12 / Ad Hoc / TestFlight 內部）。
///
/// PiP 視訊預覽浮窗（運行時開關、首次預設關、持久化
/// 保存，下次開啟 App 保持上次開/關）：開啟時偵測中
/// 切背景嘗試浮起視訊預覽窗（不保證浮起）；浮起且多工
/// 相機啟用成功時相機與偵測在背景繼續、浮窗顯示警告
/// 橫幅，聲震依通道開關/靜音/可用性；資格齊備時鎖屏
/// 亦可能續跑。收起浮窗即暫停偵測；裝置不支援多工
/// 相機/浮起失敗即降級暫停，背景已暫停者回前景不自動
/// 恢復，續跑回前景由 ContentView 以 VO 宣讀偵測仍
/// 進行。Entitlement 單一真相
/// PiPCapabilityState.canonicalText：多工相機以
/// runtime 讀回為準；本專案不附 entitlements 檔，
/// 簽名 profile 是否含 multitasking-camera-access
/// 為 unknown（App 內無法驗證，待 Howard 簽名
/// profile 確認），不宣稱須含或不需；缺失/未啟用
/// 只降級 PiP 暫停、不 crash。
/// sheet/面板開啟切背景前須先關面板（面板開啟時浮窗
/// 可能無法浮起），文案在 ContentView 明示；關閉開關
/// 後 anchor chip 保留至 disarm 非同步收尾完成
/// （ContentView 保守上限保留）。audio 背景模式供
/// 背景/浮窗期間警告音與暫停提示音（非錄音/音樂，
/// PiP 關閉仍宣告）；voip 背景模式供浮窗與背景續跑
/// 保活（非通話）；非通話宣告 voip 上架審核高風險，
/// 前提是自用側載，上架版須移除 voip 並停用浮窗。
/// 背景/鎖屏續跑耗電/發熱未真機量測。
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
                // 原生淺灰底 #E8E8E6（與 ContentView
                // PedNativeTheme.canvas/Web --canvas
                // 同值）：首幀非黑判別——冷啟動應見淺灰，
                // 全黑即首幀前閃退/未呈現（v1.42）。
                .background(Color(red: 0.910, green: 0.910,
                                  blue: 0.902))
        }
        .onChange(of: scenePhase) { _, phase in
            // 本 closure 在 @MainActor App 內，engine 存取同隔離。
            switch phase {
            case .inactive:
                engine.suspendForInactive()
            case .background:
                // PiP 開啟且多工相機 runtime 讀回啟用成功
                // 時引擎內判定背景/鎖屏續跑，否則降級
                // 暫停（profile entitlement 為 unknown，
                // 見 PiPCapabilityState.canonicalText）；
                // 本檔只轉交不另判。
                engine.suspendForBackground()
            case .active:
                // 回前景收起 PiP 浮窗/解除武裝（不依賴
                // ContentView 是否掛載；偵測仍在跑的短暫
                // inactive 例外由 engine 內把關）；背景已
                // 暫停者不自動恢復，由使用者重新啟動。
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
