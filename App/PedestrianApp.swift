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
/// 熱更新狀態機 HotUpdateSession 由本檔持有（單一真相，
/// ContentView 重建不遺失/不雙份），ContentView 只轉呼叫
/// 生命週期事件與顯示 statusText/reloadToken：啟動/回
/// 前景/停偵測且未偵測時才檢查與套用，偵測中與背景絕不
/// 切換介面或參數（已切槽 pending / 已暫存 staged 皆
/// 停止且回前景後結算）。
///
/// Shell-gate（黑屏 P0）：init 不建 WarningEngine/
/// HotUpdateSession——兩者建構含 UserDefaults 讀取、
/// 觀察者註冊、熱更新試啟動檔案 IO 等主執行緒工作，
/// 不得堵在首幀呈現之前（全黑閃退判別）。首幀先呈現
/// 淺灰 shell「啟動中」，sleep 80ms 讓首幀真的上屏後
/// 才 activate 建構兩者並切 ContentView。試啟動檢查
/// 語意保留：activate 內建 session 後立即
/// beginLaunchTrialCheckEarly，仍在 ContentView/
/// WebView 建立與 resolve 之前，未確認次數超限在此
/// 自動回退，壞包不進介面載入；session 內 once 把關
/// 並保存結果文案，ContentView 備援呼叫不重計。健康
/// 確認由 session 在介面就緒後寫入。init 唯一動作是
/// 關閉切槽閘門（lock＋Bool，無 IO），shell 期間亦
/// fail-closed 不切槽；init 不觸碰 CLLocationManager/
/// CMPedometer（定位/步態皆延後，見 SharedLocation/
/// SpeedFusion lazy 與 activateAfterFirstFrame）。
@main
@MainActor   // WarningEngine 為 @MainActor，activate 建構須在主執行緒隔離內
struct PedestrianApp: App {
    /// Shell-gate：activate 前皆 nil，只呈現淺灰 shell。
    /// 以 @State 持有 optional 參考（非 @StateObject，
    /// 因建構延後至首幀後）；ContentView 以
    /// @EnvironmentObject 訂閱兩者 @Published，本檔
    /// body 不讀其內部狀態、不需自身訂閱。activate
    /// once 把關，兩者只建一次、成對賦值，不雙份。
    @State private var engine: WarningEngine?
    @State private var hotSession: HotUpdateSession?
    @State private var activationStarted = false
    @Environment(\.scenePhase) private var scenePhase

    @MainActor
    init() {
        // 不建 engine/session、不碰定位/步態：只關閉
        // 熱更新切槽閘門（session init 原本亦先關閘門，
        // shell 期間提前 fail-closed；純 lock＋Bool）。
        HotUpdater.setDetectingActive(true)
    }

    /// 首幀 shell 呈現後啟用（once）：sleep 80ms 讓
    /// 淺灰 shell 真的上屏，再建 session（試啟動檢查
    /// 在 ContentView/WebView 之前，語意同舊 init 路徑）
    /// 與 engine，成對賦值切換至 ContentView。task 被
    /// 取消（視窗拆除）時重置 once 旗標，重掛載可重跑，
    /// 不永久卡在 shell。
    @MainActor
    private func activateAfterShellPresented() async {
        guard !activationStarted, engine == nil,
              hotSession == nil else { return }
        activationStarted = true
        try? await Task.sleep(for: .milliseconds(80))
        if Task.isCancelled {
            activationStarted = false
            return
        }
        let session = HotUpdateSession()
        session.beginLaunchTrialCheckEarly()
        let newEngine = WarningEngine()
        hotSession = session
        engine = newEngine
    }

    /// 淺灰 shell（首幀）：#E8E8E6 與 ContentView
    /// PedNativeTheme.canvas/Web --canvas 同值，冷啟動
    /// 應見淺灰「啟動中」，全黑即首幀前閃退/未呈現。
    private var launchShell: some View {
        ZStack {
            Color(red: 0.910, green: 0.910, blue: 0.902)
                .ignoresSafeArea()
            Text("啟動中")
                .font(.body)
                .foregroundColor(
                    Color(red: 0.35, green: 0.35, blue: 0.34))
        }
        .accessibilityLabel("啟動中")
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if ProcessInfo.processInfo.arguments
                    .contains("probe-plain") {
                    Text("PROBE PLAIN")
                        .font(.largeTitle)
                } else if let engine, let hotSession {
                    ContentView()
                        .environmentObject(engine)
                        .environmentObject(hotSession)
                } else {
                    launchShell
                }
            }
            // 原生淺灰底 #E8E8E6（與 ContentView
            // PedNativeTheme.canvas/Web --canvas
            // 同值）：首幀非黑判別——冷啟動應見淺灰，
            // 全黑即首幀前閃退/未呈現（v1.42）。
            .background(Color(red: 0.910, green: 0.910,
                              blue: 0.902))
            // task 綁外層 Group（跨 shell→ContentView
            // 切換不拆除重跑）；activate 內 once 把關。
            .task {
                await activateAfterShellPresented()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 本 closure 在 @MainActor App 內，engine 存取同隔離。
            // Shell 期間（engine 尚未建構）nil-guard：
            // 無偵測可停/無浮窗可收，只維持切槽閘門關閉
            // 與自動熄屏恢復，不假裝已啟用。
            guard let engine else {
                if phase != .active {
                    HotUpdater.setDetectingActive(true)
                    UIApplication.shared
                        .isIdleTimerDisabled = false
                }
                return
            }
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
