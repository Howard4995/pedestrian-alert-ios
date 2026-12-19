import CoreML
import CoreVideo
import Foundation
import Vision

/// 超類別：警告只需要「有東西、在哪、多近」，不需要細分類。
/// 細分類（機車/汽車/腳踏車）只進 debug，永遠不擋警告、不斷追蹤
/// （網頁版影片：類別互換連帶距離/方向/等級一起跳的教訓）。
enum SuperClass: String {
    case vehicle   // car / motorcycle / bicycle / bus / truck
    case person
    case `static`  // chair / bench / potted plant / 未來 ROD 的三角錐、路障等
    case unknown   // 深度未知障礙層（柱子等 COCO 外物體，見 DepthEstimator）
}

struct Detection {
    var superClass: SuperClass
    var fineLabel: String        // debug 用
    var score: Float
    /// 正規化座標（0–1），原點左上。bbox 底邊是地面幾何的輸入。
    var bbox: CGRect
}

/// YOLO26n 偵測器（自用 AGPL；上架須換 Apache-2.0 模型）。
/// CoreML 轉換：ci/convert_models.py 以 nms=True 烘入 NMS，
/// Vision 直接回 VNRecognizedObjectObservation，免自訂解碼。
/// 模型檔可由熱更新包替換（HotUpdate.swift 驗證後才載入），
/// bundle 內建一份保底，熱更新失敗永遠退回內建版。
/// COCO 80 類無柱子/樓梯/三角錐——未知障礙由 DepthEstimator 補。
final class Detector {
    private var model: VNCoreMLModel?
    private(set) var modelVersion: String = "none"

    /// 載入模型。失敗回 false，呼叫端維持 not-ready（fail-closed），
    /// 不可用「沒有偵測到」假裝「前方安全」。
    @discardableResult
    func load(modelURL: URL, version: String) -> Bool {
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            // 熱更新下載的 .mlpackage/.mlmodel 需先 compileModel 才能載入
            let compiledURL = ["mlpackage", "mlmodel"].contains(modelURL.pathExtension)
                ? try MLModel.compileModel(at: modelURL) : modelURL
            let mlModel = try MLModel(contentsOf: compiledURL, configuration: config)
            model = try VNCoreMLModel(for: mlModel)
            modelVersion = version
            return true
        } catch {
            model = nil
            modelVersion = "none"
            return false
        }
    }

    /// 載入 bundle 保底模型 Models/YOLO26n.mlpackage。
    @discardableResult
    func loadBundled() -> Bool {
        // Xcode 會把 .mlpackage 編成 .mlmodelc 放進 bundle，優先找編譯版
        guard let url = Bundle.main.url(forResource: "YOLO26n", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "YOLO26n", withExtension: "mlpackage")
        else { return false }
        return load(modelURL: url, version: "bundled-yolo26n")
    }

    var isReady: Bool { model != nil }

    /// 同步推論（在相機 queue 上呼叫，呼叫端節流）。
    /// 信心雙門檻在追蹤層處理：新 track 進場 0.45、續命 0.30；
    /// 這裡只做低門檻粗篩 0.25，把判斷留給追蹤/警告層。
    func detect(pixelBuffer: CVPixelBuffer) -> [Detection] {
        guard let model else { return [] }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFit   // letterbox，保長寬比
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let results = request.results as? [VNRecognizedObjectObservation] else {
            return []
        }
        return results.compactMap { obs in
            guard let label = obs.labels.first, label.confidence >= 0.25 else { return nil }
            // Vision bbox 原點左下 → 轉左上
            let b = obs.boundingBox
            let bbox = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            return Detection(superClass: Self.superClass(of: label.identifier),
                             fineLabel: label.identifier,
                             score: label.confidence,
                             bbox: bbox)
        }
    }

    static func superClass(of fineLabel: String) -> SuperClass {
        switch fineLabel.lowercased() {
        case "car", "motorcycle", "bicycle", "bus", "truck": return .vehicle
        case "person": return .person
        case "chair", "bench", "potted plant", "traffic cone", "barrier",
             "fire hydrant", "parking meter", "stop sign": return .static
        default: return .unknown
        }
    }
}
