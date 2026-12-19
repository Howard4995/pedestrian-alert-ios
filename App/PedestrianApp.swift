import SwiftUI

/// 行人障礙物警告 — 原生殼入口。
/// 自用優先（p12 / Ad Hoc / TestFlight 內部）；上架版須以 build flag
/// 移除 voip 背景模式並改前景定位（見 README）。
@main
@MainActor   // WarningEngine 為 @MainActor，@StateObject 初始化須在主執行緒隔離內
struct PedestrianApp: App {
    @StateObject private var engine = WarningEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
        }
    }
}
