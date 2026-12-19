import CoreGraphics
import CoreML
import CoreVideo
import Foundation

/// YOLO26n-depth：metric 公尺深度圖（自用 AGPL）。
/// 兩個用途：
/// 1. 已知障礙距離第二意見（與地面幾何交叉驗證，衝突取近、只升 caution）。
/// 2. 未知障礙層：走廊內深度顯著比預期地面近的連通區塊 → 柱子等
///    COCO 外障礙報「未知障礙」。細桿遠距解析度不足，介面須誠實標示。
/// 尺度未捲尺校準前公尺數可能偏 4–46%（官方自測），scale 預設 1.0，
/// 校準後由設定/熱更新參數填入；未校準只顯示區間。
final class DepthEstimator {
    private var model: MLModel?
    private(set) var modelVersion: String = "none"
    /// 深度尺度校準倍率（捲尺校準後填，範圍 0.5–2.0）。
    var scale: Double = 1.0

    @discardableResult
    func load(modelURL: URL, version: String) -> Bool {
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            // 熱更新下載的 .mlpackage/.mlmodel 需先 compileModel 才能載入
            let compiledURL = ["mlpackage", "mlmodel"].contains(modelURL.pathExtension)
                ? try MLModel.compileModel(at: modelURL) : modelURL
            model = try MLModel(contentsOf: compiledURL, configuration: config)
            modelVersion = version
            return true
        } catch {
            model = nil
            modelVersion = "none"
            return false
        }
    }

    @discardableResult
    func loadBundled() -> Bool {
        // Xcode 會把 .mlpackage 編成 .mlmodelc 放進 bundle，優先找編譯版
        guard let url = Bundle.main.url(forResource: "YOLO26nDepth", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "YOLO26nDepth", withExtension: "mlpackage")
        else { return false }
        return load(modelURL: url, version: "bundled-yolo26n-depth")
    }

    var isReady: Bool { model != nil }

    /// 深度圖：row-major 公尺值（已乘 scale），附寬高與擷取時間。
    struct DepthMap {
        var values: [Float]
        var width: Int
        var height: Int
        var captureT: TimeInterval
    }

    /// 同步推論（呼叫端降頻：深度不需每幀，約 2–5 Hz）。
    /// 輸入/輸出名稱依 ultralytics CoreML 匯出慣例，施工時以
    /// model.modelDescription 對照確認（首個 image 輸入、首個 multiArray 輸出）。
    func estimate(pixelBuffer: CVPixelBuffer, captureT: TimeInterval) -> DepthMap? {
        guard let model else { return nil }
        let desc = model.modelDescription
        guard let inputName = desc.inputDescriptionsByName.first(where: { $0.value.type == .image })?.key,
              let outputName = desc.outputDescriptionsByName.first(where: { $0.value.type == .multiArray })?.key
        else { return nil }
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [
                inputName: MLFeatureValue(pixelBuffer: pixelBuffer)
            ])
            let out = try model.prediction(from: input)
            guard let arr = out.featureValue(for: outputName)?.multiArrayValue else { return nil }
            // 形狀 [1,H,W] 或 [1,1,H,W] 或 [H,W]，取最後兩維。
            // 注意：convert_models.py 以 half=True 匯出，輸出可能是
            // Float16，不可假設 dataPointer 是 Float32（舊版會讀到垃圾值）；
            // 依 dataType 分支，並用 strides 處理非連續排列。
            let shape = arr.shape.map { $0.intValue }
            let strides = arr.strides.map { $0.intValue }
            guard shape.count >= 2 else { return nil }
            let h = shape[shape.count - 2], w = shape[shape.count - 1]
            guard h > 0, w > 0 else { return nil }
            let rowStride = strides[strides.count - 2]
            let colStride = strides[strides.count - 1]
            // 前導維度（batch/channel）只取第一張圖，偏移為 0
            let base = 0
            var values = [Float](repeating: 0, count: w * h)
            let s = Float(scale)
            switch arr.dataType {
            case .float32:
                let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
                for y in 0..<h {
                    for x in 0..<w {
                        values[y * w + x] = ptr[base + y * rowStride + x * colStride] * s
                    }
                }
            case .float16:
                let ptr = arr.dataPointer.bindMemory(to: UInt16.self, capacity: arr.count)
                for y in 0..<h {
                    for x in 0..<w {
                        values[y * w + x] = Float(Float16(bitPattern: ptr[base + y * rowStride + x * colStride])) * s
                    }
                }
            case .double:
                let ptr = arr.dataPointer.bindMemory(to: Double.self, capacity: arr.count)
                for y in 0..<h {
                    for x in 0..<w {
                        values[y * w + x] = Float(ptr[base + y * rowStride + x * colStride]) * s
                    }
                }
            default:
                return nil   // int32 等非深度型別：誠實回 nil，不猜
            }
            return DepthMap(values: values, width: w, height: h, captureT: captureT)
        } catch {
            return nil
        }
    }

    /// bbox 中央下半部深度中位數（公尺）。bbox 為正規化左上原點。
    func medianDepth(in map: DepthMap, bbox: CGRect) -> Double? {
        let x0 = Int(bbox.minX * CGFloat(map.width)), x1 = Int(bbox.maxX * CGFloat(map.width))
        let y0 = Int((bbox.minY + bbox.height * 0.5) * CGFloat(map.height))
        let y1 = Int(bbox.maxY * CGFloat(map.height))
        var samples: [Float] = []
        // bbox 可能超出 0–1，先夾範圍，避免 lowerBound > upperBound 崩潰
        let yLo = max(0, min(map.height, y0)), yHi = max(0, min(map.height, y1))
        let xLo = max(0, min(map.width, x0)), xHi = max(0, min(map.width, x1))
        guard yLo < yHi, xLo < xHi else { return nil }
        for y in yLo..<yHi {
            for x in xLo..<xHi {
                let v = map.values[y * map.width + x]
                if v.isFinite, v > 0.1, v < 30 { samples.append(v) }
            }
        }
        guard samples.count >= 8 else { return nil }
        samples.sort()
        return Double(samples[samples.count / 2])
    }

    /// 未知障礙掃描：走廊（中央 ±25% 寬）內，深度 < expectedGround(row)×0.75
    /// 的像素列統計。expectedGround 由 Geometry 依高度/傾角/焦距逐列給。
    /// 回傳最近異常區塊的 (距離公尺, 橫向位置 -1…1)；連續幀確認由警告層做。
    /// 施工細節（連通區塊/最小面積/牆面誤報防線）見網頁版未知障礙層實作。
    func nearestUnknownObstacle(in map: DepthMap,
                                expectedGroundDepth: (Int) -> Double?) -> (distance: Double, lateral: Double)? {
        let cx0 = map.width * 3 / 8, cx1 = map.width * 5 / 8
        var best: (distance: Double, lateral: Double)?
        var columnHits = [Int](repeating: 0, count: map.width)
        for y in 0..<map.height {
            guard let expected = expectedGroundDepth(y), expected > 0.5 else { continue }
            for x in cx0..<cx1 {
                let v = Double(map.values[y * map.width + x])
                if v.isFinite, v > 0.2, v < expected * 0.75 {
                    columnHits[x] += 1
                    if best.map({ v < $0.distance }) ?? true {
                        best = (v, Double(x) / Double(map.width) * 2 - 1)
                    }
                }
            }
        }
        // 需有一定寬度的直立區塊（≥3 欄各 ≥8 列命中），濾單點噪聲
        let solidColumns = columnHits.filter { $0 >= 8 }.count
        guard solidColumns >= 3 else { return nil }
        return best
    }
}
