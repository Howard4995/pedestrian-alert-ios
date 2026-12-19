import SwiftUI
import AVFoundation

/// 主畫面：狀態帶 + 鳥瞰圖（BEV）+ 最近障礙巨字 + 一顆按鈕。
/// 橫幅/巨字/BEV/聲音/震動全部讀同一個 WarningEngine.state（單一真相），
/// 不允許各畫各的（網頁版「紅橫幅＋沒有已知障礙物」矛盾的教訓）。
struct ContentView: View {
    @EnvironmentObject var engine: WarningEngine

    var body: some View {
        VStack(spacing: 0) {
            statusBand
            birdEyeView
                .frame(maxHeight: .infinity)
            nearestCard
            controls
        }
        .background(Color.black)
        .onAppear { engine.prepare() }
    }

    // MARK: - 狀態帶（顏色 = 警告等級，綠色僅在全齊備時出現）
    private var statusBand: some View {
        Text(engine.state.bannerText)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(engine.state.bannerColor)
    }

    // MARK: - 鳥瞰圖佔位（施工：FOV 楔形外塗暗、3/6m 環、只標最近一個、
    //        未知/側邊邊緣箭頭、ego 圓點、較遠灰色；覆蓋範圍不可誇大）
    private var birdEyeView: some View {
        ZStack {
            Color(white: 0.08)
            // 相機預覽層：PiP 的 activeVideoCallSourceView 必須是這個 view。
            // 施工時改 UIViewRepresentable 包 CameraSession.previewLayer。
            CameraPreviewView(session: engine.camera.session)
                .opacity(engine.isRunning ? 0.35 : 0)
            if !engine.isRunning {
                VStack(spacing: 8) {
                    Text("行人障礙物警告（原型）")
                        .font(.title3.bold()).foregroundStyle(.white)
                    Text("目前認不出樓梯、坑洞、三角錐、玻璃門。\n距離未校準前僅供參考，不能取代看路。")
                        .font(.footnote).foregroundStyle(.gray)
                        .multilineTextAlignment(.center)
                }
                .padding()
            }
        }
    }

    // MARK: - 最近障礙巨字（兩行結構 + 自適應縮字，禁止溢出裁切）
    private var nearestCard: some View {
        VStack(spacing: 2) {
            Text(engine.state.nearestTitle)          // 例：「↗ 車輛 右前」
                .font(.system(size: 34, weight: .bold))
            Text(engine.state.nearestDistance)       // 例：「約 3.2–4.8 公尺」
                .font(.system(size: 28, weight: .semibold))
            Text(engine.state.nearestSub)            // 例：「請往左閃避」
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    // MARK: - 控制（一顆主按鈕；靜音/設定為次要）
    private var controls: some View {
        HStack(spacing: 16) {
            Button(engine.isRunning ? "停止" : "開始偵測") {
                if engine.isRunning { engine.stop() } else { engine.start() }
            }
            .font(.title3.bold())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(engine.isRunning ? Color.red : Color.green)
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 14))

            Button("靜音30秒") { engine.mute(seconds: 30) }
                .foregroundStyle(.white)
        }
        .padding()
    }
}

/// AVCaptureVideoPreviewLayer 的 SwiftUI 包裝。
/// PiP 配方需要「正在顯示預覽的 view」作為 activeVideoCallSourceView，
/// 因此 preview layer 必須掛在這個 view 上並保持強引用鏈。
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
