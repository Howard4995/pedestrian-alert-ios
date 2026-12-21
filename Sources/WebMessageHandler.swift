import Foundation
import UIKit
import WebKit

/// ack 的 render 結果（P0-1 健康證明分級）：JS 在每個 ack
/// 呼叫點標該包實際結果。只有 .ok（renderBody 完整成功 +
/// 雙 rAF）准 WebBridge paint-confirm/續綠窗/認指紋/
/// onLoaded；.stale（過期包）/.invalid（驗證失敗）/
/// .exception（render throw）/.hidden（hidden 未畫）/
/// .unknown（缺欄/型別錯/白名單外，含舊版 bridge.js）
/// 一律只作存活證明。白名單外不猜測、不預設 .ok。
enum AckRenderResult: String {
    case ok, stale, invalid, exception, hidden, unknown

    /// 白名單解析：只有五個 JS 合法值原樣成立（.unknown
    /// 本身亦可由 JS 明送，結果相同）；其餘一律 .unknown。
    static func parse(_ raw: Any?) -> AckRenderResult {
        (raw as? String).flatMap(AckRenderResult.init(rawValue:))
            ?? .unknown
    }
}

/// ack 版面幾何（v1.44 空白修復）：render=ok 只證明 JS
/// 畫完，不證明版面沒塌（WebView 零高/CSS 高度鏈塌陷時
/// DOM 全在、像素全無）。JS 在原生注入 __pedestrianAckGeo
/// 旗標時於 ack 帶 geo{innerH,wrap,bev,actions rect}，
/// WebBridge 以 isDegenerate 判定塌陷：退化走 loadFailed
/// 備援、不 paint-confirm、不 confirmHealthy。缺 geo
/// （舊包/量測失敗/格式錯）解析為 nil，呼叫端 fail-closed
/// 同退化處理——新殼的 bundled/熱更新 UI 皆應帶 geo，
/// 缺席即不可證明版面成立。門檻取保守下限（遠低於任何
/// iPhone 直/橫向正常值：innerH 直向 >=568、橫向 >=320，
/// bev 直向吃剩餘高通常 >200、橫向全高 >250，actions
/// 直向 66 起、橫向兩列 116 起），只擋近零塌陷，不誤殺
/// 小高度/大字級/鍵盤縮高時的正常版面。
struct AckGeometry {
    var innerH: Double
    var wrapW: Double
    var wrapH: Double
    var bevW: Double
    var bevH: Double
    var actionsH: Double

    var isDegenerate: Bool {
        innerH < 180 || wrapW < 180 || wrapH < 140
            || bevW < 120 || bevH < 60 || actionsH < 36
    }

    /// 防禦解析：geo 須為 dict、innerH 為有限數、三 rect
    /// 恰 [x,y,w,h] 有限數；任一不符回 nil（fail-closed，
    /// 不以部分幾何猜測版面成立）。數值夾 0...100000，
    /// 負值/天文數字不進判定。
    static func parse(_ raw: Any?) -> AckGeometry? {
        guard let dict = raw as? [String: Any],
              let innerH = number(dict["innerH"]),
              let wrap = rect(dict["wrap"]),
              let bev = rect(dict["bev"]),
              let actions = rect(dict["actions"])
        else { return nil }
        return AckGeometry(innerH: innerH,
                           wrapW: wrap.w, wrapH: wrap.h,
                           bevW: bev.w, bevH: bev.h,
                           actionsH: actions.h)
    }

    private static func number(_ raw: Any?) -> Double? {
        guard let raw,
              CFGetTypeID(raw as CFTypeRef)
                != CFBooleanGetTypeID(),
              let n = raw as? NSNumber else { return nil }
        let v = n.doubleValue
        guard v.isFinite else { return nil }
        return min(max(v, 0), 100_000)
    }

    private static func rect(
        _ raw: Any?) -> (w: Double, h: Double)? {
        guard let arr = raw as? [Any], arr.count == 4,
              number(arr[0]) != nil, number(arr[1]) != nil,
              let w = number(arr[2]), let h = number(arr[3])
        else { return nil }
        return (w, h)
    }
}

/// 網頁按鈕事件 -> 原生（JS -> Swift 單向）。
///
/// JS 端呼叫格式（唯一入口，type 必填）：
/// ```js
/// window.webkit.messageHandlers.native.postMessage({ type: "start" });
/// window.webkit.messageHandlers.native.postMessage({ type: "stop" });
/// window.webkit.messageHandlers.native.postMessage({ type: "toggleMute" });
/// window.webkit.messageHandlers.native.postMessage({ type: "settingsOpen" });
/// window.webkit.messageHandlers.native.postMessage({ type: "settingsClose" });
/// window.webkit.messageHandlers.native.postMessage({ type: "ready" });
/// window.webkit.messageHandlers.native.postMessage({ type: "ack", seq: 42, gen: 1, render: "ok" });  // gen 必填，須等於快照 gen，缺/錯被 gate 擋；render 見 AckRenderResult
/// window.webkit.messageHandlers.native.postMessage({
///   type: "settings",
///   values: { phoneHeightM: 1.10, soundOn: true }   // 只送有改的欄位
/// });
/// window.webkit.messageHandlers.native.postMessage({ type: "clearSettings" });
/// window.webkit.messageHandlers.native.postMessage({ type: "openNativeControl" });
/// ```
///
/// 定版單套：handler 名只有 `native`，bridge.js 同步使用此名。
/// 事件：ready/ack{seq,gen,render,geo?}/start/stop/toggleMute/settingsOpen/
/// settingsClose/settings{values}/clearSettings/openNativeControl。舊別名（mute30/
/// preview*/settingsToggle 等）一律不受理，避免雙套協定漂移。
/// 來源檢查（P0-3）：只收主 frame、且 frame URL 恰為目前載入根目錄
/// 的 index.html 的訊息；子 frame / 其他 file 路徑 / 遠端頁面全擋。
/// allowedRootURL 未設定時 fail-closed 全擋。
///
/// 事件 -> 原生對應：
/// - ready            -> 重置 sheet 同步狀態、engine.prepare()、呼叫 onReady
/// - ack {seq,gen,render,geo?}
///                    -> onAck(seq, render, geo)（gen 由 gate 驗證等於目前
///                       載入世代；render 白名單解析，缺失/型別錯/
///                       白名單外一律 .unknown，見 AckRenderResult。
///                       只有 .ok 是 paint 健康證明，非 ok 只作
///                       存活證明，分級在 WebBridge onAck）
/// - start            -> engine.start()（已在跑則忽略，避免重啟 watchdog/相機；
///                       非前景（inactive/background）一律拒，見下；
///                       零警告通道（雙關/靜音＋震動關）拒啟動，A8b）
/// - stop             -> engine.stop()（未在跑則忽略）
/// - toggleMute       -> engine.toggleMute()（靜音 30 秒，再按取消；只擋聲音不擋震動；
///                       震動關閉時拒靜音，避免零警告通道，A8b）
/// - settingsOpen/Close
///                    -> onSettingsVisibilityChange(Bool)
///                       設定頁是網頁 sheet（bridge.js setSheet），原生據此
///                       壓掉預覽小窗（engine.webSettingsOpen）。
/// - settings {values}-> 節流合併後逐欄寫入 engine（數值夾在 UI 範圍內；
///                       不可把聲音與震動同時關掉、靜音中不可關震動、
///                       不可 clearSettings）
/// - clearSettings    -> engine.clearSettings()（偵測中拒絕）
/// - openNativeControl-> onOpenNativeControl（Web 設定「背景與
///                       車路（原生控制）」入口；只開原生控制
///                       sheet，不改任何開關，JS 不持有真相）
/// 未知 type / 格式錯誤一律忽略，不 crash、不假裝成功。
/// 前景把關（P0-1）：start/settings/clearSettings 只在
/// applicationState == .active 受理；背景/inactive 一律拒
/// 且不排隊到回前景自動執行——voip 保活使 suspend 後排隊
/// 的 JS 訊息真送達，背景 start 不可重啟引擎、背景
/// settings/clearSettings 不可整包改設定。回前景須由
/// 使用者重新操作。stop 為安全動作，任何狀態受理。
///
/// 生命週期：WKUserContentController 會強引用 handler。本 handler 只弱引用
/// engine、callback 由持有者管理；webView 釋放前請呼叫 uninstall(from:)
/// 解除註冊，避免 controller 洩漏 handler。
final class WebMessageHandler: NSObject, WKScriptMessageHandler {

    /// 定版 handler 名（JS: messageHandlers.native），只註冊這一個。
    static let handlerName = "native"

    private weak var engine: WarningEngine?

    /// 目前允許的介面根目錄（WebBridge 載入前設定、卸載時清除）。
    /// nil 時所有訊息一律拒絕（fail-closed）。
    var allowedRootURL: URL?
    /// 網頁載入完成（ready）：持有者可在此推送第一份狀態快照回 JS。
    var onReady: (@MainActor () -> Void)?
    /// JS 處理快照後的 ack（seq 為該快照序號，render 為
    /// 該包實際結果、geo 為版面幾何；只有 .ok 且幾何
    /// 非退化是健康證明，見 AckRenderResult/AckGeometry）。
    var onAck: (@MainActor (Int, AckRenderResult,
                            AckGeometry?) -> Void)?
    /// 設定頁開/關請求。未設定時 settingsOpen/Close/Toggle 為 no-op
    /// （網頁 sheet 自己開關，不依賴原生）。
    var onSettingsVisibilityChange: (@MainActor (Bool) -> Void)?
    /// Web 設定入口請求開原生控制 sheet（持有者呈現；
    /// 前景把關與節流在本檔，開關真相只在原生）。
    var onOpenNativeControl: (@MainActor () -> Void)?

    /// 目前原生認知的設定頁開關狀態（快照 settingsOpen 回送 JS 同步）。
    private(set) var settingsOpen = false
    /// 設定節流：滑桿 input 連發只合併最新值，120ms 後一次套用，
    /// 避免 60Hz 寫 engine/UserDefaults 並觸發快照風暴（P1）。
    private var pendingSettings: [String: Any] = [:]
    private var settingsFlushWork: DispatchWorkItem?
    /// 待送設定最早入列時刻：節流不可被連續 input 無限延後（餓死）。
    private var pendingSettingsSince: Date?
    /// ready 只收一次/每載入世代：JS 重複送 ready 會重置原生凍結
    /// 偵測與恢復計數（WebBridge.onReady），等於自帶看門狗解除鍵。
    /// load/detach/recover 時由 resetTransientState(rearmReady:) 重新武裝。
    private var readyArmed = true
    static let knownSettingKeys: Set<String> = [
        "phoneHeightM", "longEdgeFovDeg", "depthScale", "walkSpeed",
        "previewOn", "soundOn", "vibrationOn", "depthOn", "perfOn",
    ]
    /// 控制事件最小間隔（JS 端已有 pending 鎖，這是原生第二道防連按/灌爆）。
    private var lastControlAt: [String: Date] = [:]
    /// 已註冊的 controller（弱引用）：重複 install 同名 handler
    /// 行為未定義（可能例外），以此冪等化；uninstall 後清除。
    private weak var installedController: WKUserContentController?

    init(engine: WarningEngine) {
        self.engine = engine
        super.init()
    }

    /// 註冊到 WKWebView 的 userContentController（單一定版名）。
    /// 同一個 controller 只呼叫一次；重複註冊同名 handler 行為未定義。
    @MainActor   // WKUserContentController 為 @MainActor API；呼叫端 makeUIView/dismantleUIView 亦然
    func install(into controller: WKUserContentController) {
        guard installedController !== controller else { return }
        if let installedController {
            installedController.removeScriptMessageHandler(
                forName: Self.handlerName)
        }
        controller.add(self, name: Self.handlerName)
        installedController = controller
    }

    /// webView 釋放前解除註冊，斷開 controller 對 handler 的強引用。
    @MainActor
    func uninstall(from controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: Self.handlerName)
        if installedController === controller { installedController = nil }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              // P0-3 frame 檢查：只收主 frame，且其 URL 恰為允許根目錄
              // 的 index.html（子 frame、其他本機檔案、遠端頁全擋）。
              message.frameInfo.isMainFrame,
              let root = allowedRootURL,
              let frameURL = message.frameInfo.request.url,
              frameURL.isFileURL,
              frameURL.query == nil, frameURL.fragment == nil,
              // P1-2：同 WebBridge 導航鎖，/var 與 /private/var
              // 正規化差異不可把合法主 frame 訊息全擋下（ready 永不
              // 到達、恢復迴圈）；兩邊解 symlink 後再比。
              frameURL.standardizedFileURL.resolvingSymlinksInPath().path
                == root.standardizedFileURL.appending(path: "index.html")
                    .resolvingSymlinksInPath().path,
              let body = message.body as? [String: Any], body.count <= 5,
              let type = body["type"] as? String, type.count <= 32
        else { return }
        // WebKit 保證在主執行緒回呼；engine 為 @MainActor，assumeIsolated 安全。
        MainActor.assumeIsolated {
            handle(type: type, body: body)
        }
    }

    @MainActor
    private func handle(type: String, body: [String: Any]) {
        guard let engine else { return }
        switch type {
        case "ready":
            guard readyArmed else { return }
            readyArmed = false
            // 新頁面 sheet 必為關閉：先同步原生認知，避免重載後
            // webSettingsOpen 殘留 true 永久壓掉預覽（P1 sheet 同步）。
            resetTransientState()
            engine.prepare()
            onReady?()
        case "ack":
            // render 缺失/白名單外解析為 .unknown（舊包不冒充
            // 健康）；ack 本體仍轉交作存活證明，不在此丟棄。
            if let seq = Self.intValue(body["seq"]), seq > 0 {
                onAck?(seq, AckRenderResult.parse(body["render"]),
                       AckGeometry.parse(body["geo"]))
            }
        case "start":
            // 背景/inactive 拒絕（不排隊、不自動執行）；
            // engine.start() 另有前景把關縱深防禦。
            guard UIApplication.shared.applicationState == .active
            else { return }
            // start/stop 共用節流鍵：分開計時可交替連按以 3Hz 重啟相機。
            guard controlAllowed("run") else { return }
            flushPendingSettings()
            // A8b 啟動前零警告通道把關：雙通道關閉、或靜音中
            // 且震動關閉（舊持久化狀態/靜音先行）一律拒啟動，
            // 不可啟動後才靠降級橫幅揭露。先 flush 待套設定，
            // 使用者剛開啟通道的意圖先入帳再檢查。
            guard engine.vibrationOn
                    || (engine.soundOn && !engine.muted)
            else { return }
            if !engine.isRunning { engine.start() }
        case "stop":
            // 停止永不被節流擋下（安全動作）；只記錄時刻，
            // 使緊接的 start 受節流，交替連按仍被限制。
            lastControlAt["run"] = Date()
            flushPendingSettings()
            if engine.isRunning { engine.stop() }
        case "toggleMute":
            guard controlAllowed("toggleMute") else { return }
            // A8b：震動關閉（偵測中另看實測就緒）時靜音即零
            // 警告通道，拒絕進入靜音；取消靜音永遠放行。
            guard engine.muted
                    || (engine.isRunning
                        ? engine.vibrationChannelReady
                        : engine.vibrationOn)
            else { return }
            engine.toggleMute()
        case "settingsOpen":
            // open/close 共用節流鍵：分開計時可交替連發讓 sheet 與
            // 原生預覽壓制狀態 5Hz 閃爍（同 start/stop 共用鍵理由）。
            guard controlAllowed("sheet", interval: 0.2) else { return }
            setSettingsOpen(true)
        case "settingsClose":
            guard controlAllowed("sheet", interval: 0.2) else { return }
            flushPendingSettings()
            setSettingsOpen(false)
        case "settings":
            // 背景/inactive 拒絕且不入列：節流待套設定不可
            // 在背景或回前景時自動套用。
            guard UIApplication.shared.applicationState == .active
            else { return }
            if let values = body["values"] as? [String: Any],
               values.count <= 8 {
                queueSettings(values)
            }
        case "clearSettings":
            // JS 控制邊界：偵測中不准整包重置校準/聲音/震動設定；
            // 背景/inactive 一律拒（不排隊自動執行）。
            guard UIApplication.shared.applicationState == .active,
                  !engine.isRunning,
                  controlAllowed("clearSettings", interval: 1) else { return }
            pendingSettings = [:]
            pendingSettingsSince = nil
            settingsFlushWork?.cancel(); settingsFlushWork = nil
            engine.clearSettings()
        case "openNativeControl":
            // 只開原生面板、不改開關；背景/inactive 拒
            // （不排隊回前景自動彈面板），節流防連發。
            guard UIApplication.shared.applicationState == .active,
                  controlAllowed("openNativeControl",
                                 interval: 0.3) else { return }
            onOpenNativeControl?()
        default:
            break // 未知事件忽略（熱更新顯示層送新事件時舊殼不 crash）
        }
    }

    /// 頁面重載/死亡恢復時由 WebBridge 呼叫：sheet 認知歸零、
    /// 未套用的節流設定丟棄、控制節流重置，不殘留舊頁面狀態。
    @MainActor
    func resetTransientState(rearmReady: Bool = false) {
        if rearmReady { readyArmed = true }
        // 待套用設定是使用者已表達的意圖（120ms 節流窗內頁面死亡/
        // 重載不該把它吞掉，否則設定看似改了、實際沒生效）：
        // 重置前先套用，再清其餘暫態。flush 本身會清 pending；
        // 非前景時 flush 依前景把關丟棄，不背景/回前景自動套用。
        flushPendingSettings()
        lastControlAt = [:]
        if settingsOpen || engine?.webSettingsOpen == true {
            setSettingsOpen(false)
        } else {
            settingsOpen = false
        }
    }

    @MainActor
    private func controlAllowed(_ type: String,
                                interval: TimeInterval = 0.3) -> Bool {
        let now = Date()
        if let last = lastControlAt[type],
           now.timeIntervalSince(last) < interval { return false }
        lastControlAt[type] = now
        return true
    }

    @MainActor
    private func queueSettings(_ values: [String: Any]) {
        // 只存已知欄位：未知鍵跨訊息累積不進 pending 佔記憶體。
        for (key, value) in values where Self.knownSettingKeys.contains(key) {
            pendingSettings[key] = value
        }
        guard !pendingSettings.isEmpty else { return }
        let now = Date()
        if pendingSettingsSince == nil { pendingSettingsSince = now }
        // 120ms 合併窗，但自最早入列起最多等 500ms：連續滑桿 input
        // 每則都重設計時器的舊寫法會讓設定永遠不套用（餓死）。
        let waited = now.timeIntervalSince(pendingSettingsSince ?? now)
        let delay = min(0.12, max(0.01, 0.5 - waited))
        settingsFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flushPendingSettings() }
        }
        settingsFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @MainActor
    private func flushPendingSettings() {
        settingsFlushWork?.cancel(); settingsFlushWork = nil
        // 節流計時器在切 inactive/背景後才觸發（或重載重置
        // 時已非前景）：待套設定直接丟棄，不在背景套用、
        // 也不留到回前景自動套用；使用者回前景重新操作。
        guard UIApplication.shared.applicationState == .active else {
            pendingSettings = [:]; pendingSettingsSince = nil; return
        }
        guard !pendingSettings.isEmpty, let engine else {
            pendingSettings = [:]; pendingSettingsSince = nil; return
        }
        let values = pendingSettings
        pendingSettings = [:]
        pendingSettingsSince = nil
        applySettings(values, to: engine)
    }

    @MainActor
    private func setSettingsOpen(_ open: Bool) {
        settingsOpen = open
        engine?.webSettingsOpen = open   // ContentView 據此壓原生預覽小窗
        onSettingsVisibilityChange?(open)
    }

    /// 設定值逐欄套用：只認 engine 已有的欄位，數值夾在設定頁 UI 範圍內
    /// （與 index.html 的 min/max 一致），
    /// 型別不對或非有限數值直接跳過該欄，不整包失敗。
    @MainActor
    private func applySettings(_ values: [String: Any], to engine: WarningEngine) {
        // A8 同值不寫入：Swift didSet 同值賦值亦觸發，engine
        // saveSettings 會 bump generation＋清 track/深度快照＋
        // 失效已發布狀態。滑桿拖動節流 flush 反覆送同值（夾
        // 範圍後相同亦然）、或未送的 sound/vibration 以現值
        // 回寫，都不可反覆清警告歷史；真變更才寫入觸發失效。
        // engine 端 didSet 另有同值把關（縱深防禦）。
        if let v = Self.numberValue(values["phoneHeightM"]) {
            let clamped = Self.clamp(v, 0.8, 1.4)
            if clamped != engine.phoneHeightM {
                engine.phoneHeightM = clamped
            }
        }
        if let v = Self.numberValue(values["longEdgeFovDeg"]) {
            let clamped = Self.clamp(v, 40, 85)
            if clamped != engine.longEdgeFovDeg {
                engine.longEdgeFovDeg = clamped
            }
        }
        if let v = Self.numberValue(values["depthScale"]) {
            let clamped = Self.clamp(v, 0.5, 2.0)
            if clamped != engine.depthScale { engine.depthScale = clamped }
        }
        if let v = Self.numberValue(values["walkSpeed"]) {
            let clamped = Self.clamp(v, 0.6, 2.2)
            if clamped != engine.walkSpeed { engine.walkSpeed = clamped }
        }
        if let v = Self.boolValue(values["previewOn"]),
           v != engine.previewOn { engine.previewOn = v }
        if let v = Self.boolValue(values["perfOn"]),
           v != engine.perfOn { engine.perfOn = v }
        // JS 控制邊界（A8b）：聲音與震動不可同時關閉，不限
        // 偵測中——未啟動時雙關、啟動即零警告通道；靜音中關
        // 震動同屬零有效通道，一併擋下。同包同時送兩者也擋。
        // 例外只開不關（單調開啟）不擋：舊狀態靜音＋雙關時
        // 開啟聲音雖在靜音期仍零通道，擋下會困死無法修復；
        // 啟動把關仍擋到靜音結束或震動開啟為止。
        let wantSound = Self.boolValue(values["soundOn"]) ?? engine.soundOn
        let wantVibration = Self.boolValue(values["vibrationOn"])
            ?? engine.vibrationOn
        let zeroChannel = !wantVibration
            && !(wantSound && !engine.muted)
        let onlyTurningOn = (!engine.soundOn || wantSound)
            && (!engine.vibrationOn || wantVibration)
        if !(zeroChannel && !onlyTurningOn) {
            if wantSound != engine.soundOn { engine.soundOn = wantSound }
            if wantVibration != engine.vibrationOn {
                engine.vibrationOn = wantVibration
            }
        }
        if let v = Self.boolValue(values["depthOn"]),
           v != engine.depthOn { engine.depthOn = v }
    }

    // MARK: - 值萃取（JS 橋接過來的是 NSNumber，需分清 bool 與 number）

    private static func numberValue(_ raw: Any?) -> Double? {
        // 同 boolValue：不能用 `is Bool` 判別，NSNumber(1) 也會通過，
        // 會誤殺 walkSpeed: 1 這類合法數值；用 CFBoolean 型別排除。
        guard let raw,
              CFGetTypeID(raw as CFTypeRef) != CFBooleanGetTypeID(),
              let n = raw as? NSNumber else { return nil }
        let v = n.doubleValue
        return v.isFinite ? v : nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        // NSNumber(1) 也能 as? Bool 成功，必須用 CFBoolean 型別判別，
        // 否則 settings {soundOn: 1} 這種錯誤格式會被誤收。
        guard CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID(),
              let b = raw as? Bool else { return nil }
        return b
    }

    private static func intValue(_ raw: Any?) -> Int? {
        guard let v = numberValue(raw), v == v.rounded(),
              v >= 0, v <= 1_000_000_000 else { return nil }
        return Int(v)
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), hi)
    }
}
