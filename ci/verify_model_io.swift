// 模型 I/O 驗證（macOS runner 上以 CoreML 本體驗，不需 pip coremltools）。
// 用法：swift ci/verify_model_io.swift Models/YOLO26n.mlpackage \
//         Models/YOLO26nDepth.mlpackage \
//         Models/DepthAnythingV2SmallF16.mlpackage \
//         Models/DepthAnythingV3Small.mlpackage
//       （.mlmodelc 路徑亦可，依檔名分派預期介面；恰五顆都必須給、不得重複）
// 斷言與 ci/verify_models.py 的 IO_EXPECT 一致、與 Swift 端
// validateInterface 契約一致：
//   YOLO26n      image 輸入 640x640（舊 416 拒載），輸出恰為 coordinates + confidence
//                兩路 multiArray（nms 已烘入）；classLabels 恰為
//                COCO 80 類且順序相符（與 Detector.validateInterface
//                同一契約——Detector 載入時逐一比對、不符拒載，
//                bundled 模型標籤若錯位/缺失真機會失明，必須在
//                archive 前先在此擋下）
//   YOLO26nDepth image 輸入 768x768（舊 640 拒載），輸出恰為一路 multiArray，
//                名稱不限（bundled 實檔輸出名為 var_1249，ultralytics
//                匯出不保證叫 depth；DepthEstimator 亦以「恰一路
//                multiArray」辨識、不認名稱，寫死名稱會誤殺正常模型）
//   DepthAnythingV2SmallF16 image 518x392，輸出恰 depth 一路 image
//   DepthAnythingV3Small image 504x504，輸出恰 depth_inv 一路
//                multiArray 且形狀恰 [1,504,504]（exactShape，不接受
//                [504,504]/[1,1,504,504]/彈性維）；inverse depth
//                越大越近（方向語意由 ci/test_depth_direction.py
//                鏡像錨定擬合 a>0 把關；此處合成推論另做方向煙霧，
//                見下）
// 另斷言：恰一路 image 輸入、無必填非 image 輸入（App 不會代填）、
// 輸出浮點型別與形狀（-1 為彈性維度，見 DepthEstimator 形狀規則）。
// 介面通過後再做合成推論（非均勻非對稱圖案、CPU only 求可重現）：
// 輸出須存在、形狀與宣告相符（彈性維度以實際值驗）、數值全有限；
// 偵測兩路實際列數 N 須相等且 <= 4096（宣告彈性時只有實際值能
// 證明，NMS 兩路列數不一致或爆量真機配對必錯）；深度（含 DA3
// depth_inv、DA2 depth image）另須有正值且左右三分之一均值皆
// 為正、相對差異 > 0.5%（方向煙霧：非對稱輸入下常數/塌陷輸出
// 擋下；只驗差異量、不預設哪側較近——亮度不決定近遠，符號
// 方向由錨定擬合 a>0 把關）。全零/NaN/常數深度圖介面再對也
// 是壞模型；均勻灰圖餵不出空間差異，故合成圖案不可退回均勻。
// 只驗介面擋不住權重損壞到輸出 NaN 的模型，故推論檢查不可省。
// .mlpackage/.mlmodel 必須先 MLModel.compileModel(at:) 編成 .mlmodelc
// 才能 MLModel(contentsOf:)（與 Detector/DepthEstimator 載入路徑一致）；
// 直接 contentsOf: .mlpackage 必失敗，archive 前 verify 會恆紅。
// 任一不符 exit 1。防 imgsz 轉錯、兩顆模型互換、nms 未烘入等介面錯誤
// 在 archive 前就擋下，而不是裝到手機才 fail-closed 停用偵測。
import CoreML
import CoreVideo
import Foundation

struct Expect {
    let imageWidth: Int
    let imageHeight: Int
    /// 具名輸出（偵測/DA2/DA3）；YOLO 深度為空，改驗 singleArrayOutput。
    let namedOutputs: [String]
    /// 恰一路 multiArray 輸出、名稱不限（YOLO 深度模型）。
    let singleArrayOutput: Bool
    let isDepth: Bool
    var imageOutput: Bool = false
    /// 具名 multiArray 輸出的恰確形狀（DA3 depth_inv
    /// [1,504,504]）；nil 表示走一般形狀規則。
    var exactShape: [Int]? = nil
    /// inverse depth（越大越近，DA3）；合成推論正值檢查
    /// 與 isDepth 共用，方向擬合 a>0 見
    /// ci/test_depth_direction.py。
    var inverseDepth: Bool = false
}

let expects: [String: Expect] = [
    "YOLO26n": Expect(imageWidth: 640, imageHeight: 640,
                      namedOutputs: ["coordinates", "confidence"],
                      singleArrayOutput: false, isDepth: false),
    "YOLO26nDepth": Expect(imageWidth: 768, imageHeight: 768,
                           namedOutputs: [],
                           singleArrayOutput: true, isDepth: true),
    "DepthAnythingV2SmallF16": Expect(
        imageWidth: 518, imageHeight: 392,
        namedOutputs: ["depth"], singleArrayOutput: false,
        isDepth: false, imageOutput: true),
    "DepthAnythingV3Small": Expect(
        imageWidth: 504, imageHeight: 504,
        namedOutputs: ["depth_inv"], singleArrayOutput: false,
        isDepth: true, exactShape: [1, 504, 504],
        inverseDepth: true),
    "DepthPro2B": Expect(
        imageWidth: 512, imageHeight: 384,
        namedOutputs: ["inverse_depth"],
        singleArrayOutput: false,
        isDepth: true, exactShape: [1, 384, 512],
        inverseDepth: true),
    // S：frame fp16 [1,3,360,640]（function
    // res_640x360）、inverse_depth [1,360,640]、
    // MLState w4、GPU。imageWidth/Height 僅供合成圖。
    "DepthPro2S": Expect(
        imageWidth: 640, imageHeight: 360,
        namedOutputs: ["inverse_depth"],
        singleArrayOutput: false,
        isDepth: true, exactShape: [1, 360, 640],
        inverseDepth: true),
]

/// COCO 80 類順序契約，須與 Sources/Detector.swift 的
/// expectedClassLabels 逐字一致（改一邊必須改另一邊，另有
/// ci/verify_models.py 的 COCO_CLASS_LABELS 三處同步）。
/// 比對方式亦鏡像 Detector：lowercased + trim whitespaces 後
/// 逐一相等——CI 不得比真機嚴（誤殺正常模型）也不得鬆
/// （放行真機拒載的模型）。
let expectedClassLabels: [String] = [
    "person", "bicycle", "car", "motorcycle", "airplane", "bus",
    "train", "truck", "boat", "traffic light", "fire hydrant",
    "stop sign", "parking meter", "bench", "bird", "cat", "dog",
    "horse", "sheep", "cow", "elephant", "bear", "zebra",
    "giraffe", "backpack", "umbrella", "handbag", "tie",
    "suitcase", "frisbee", "skis", "snowboard", "sports ball",
    "kite", "baseball bat", "baseball glove", "skateboard",
    "surfboard", "tennis racket", "bottle", "wine glass", "cup",
    "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog",
    "pizza", "donut", "cake", "chair", "couch", "potted plant",
    "bed", "dining table", "toilet", "tv", "laptop", "mouse",
    "remote", "keyboard", "cell phone", "microwave", "oven",
    "toaster", "sink", "refrigerator", "book", "clock", "vase",
    "scissors", "teddy bear", "hair drier", "toothbrush",
]

var failures = 0
func fail(_ message: String) {
    print("::error::model I/O: \(message)")
    failures += 1
}

func checkShape(base: String, name: String, shape: [Int],
                expect: Expect, declared: Bool = true,
                constraint: MLMultiArrayConstraint? = nil) {
    // DA3 depth_inv 恰 [1,504,504]：宣告與實際形狀皆須
    // 逐維相等，彈性維（-1/0）/rank 漂移一律拒。
    if let exactShape = expect.exactShape {
        if shape != exactShape {
            fail("\(base): output '\(name)' shape \(shape), "
                + "expected exactly \(exactShape)")
        }
        return
    }
    // 宣告形狀含 0/空時鏡像 Detector 的 shapeRange 證明：
    // 列數 range 上界 >0、末維 range 涵蓋 4/80，固定
    // 0 列壞模型 CI 先擋，不等真機拒載。無界上界哨兵
    // 與 Detector 同判讀：真機 row range {0, Int.min}，
    // length<0（含 Int.min）/Int.max 皆視為無界
    // （上界 Int.max）；location 負值（含 Int.min/-1）
    // 為下界未定哨兵，有效下界以 0 計，length 有限時
    // 上界仍以原始 location+length 計、不憑空放大。
    // 合成推論實際形狀把關不變。
    if declared, !expect.isDepth,
       shape.isEmpty || shape.contains(0) {
        let lastDim = name == "coordinates" ? 4 : 80
        func rangeLower(_ r: NSRange) -> Int {
            max(r.location, 0)
        }
        func rangeUpper(_ r: NSRange) -> Int? {
            if r.length < 0 || r.length == Int.max {
                return Int.max
            }
            let (sum, overflow) = r.location
                .addingReportingOverflow(r.length)
            return overflow ? Int.max : sum
        }
        guard let constraint,
              constraint.shapeConstraint.type == .range else {
            fail("\(base): output '\(name)' shape \(shape) "
                + "without range constraint")
            return
        }
        let ranges = constraint.shapeConstraint
            .sizeRangeForDimension.map { $0.rangeValue }
        guard ranges.count == 2,
              let rowUpper = rangeUpper(ranges[0]),
              rowUpper > 0, rangeLower(ranges[0]) <= 4096,
              let lastUpper = rangeUpper(ranges[1]),
              rangeLower(ranges[1]) <= lastDim,
              lastUpper >= lastDim else {
            fail("\(base): output '\(name)' shapeRange "
                + "\(ranges) cannot produce [N,\(lastDim)]")
            return
        }
    }
    if shape.isEmpty {
        // 宣告 shape 空 = 只由 shapeRange 描述（Detector
        // 以 range 證明彈性後接受）；實際推論 shape 空
        // 是壞輸出，必須 fail。
        if !declared || expect.isDepth {
            fail("\(base): output '\(name)' has empty shape")
        }
        return
    }
    // 彈性維度在 constraint.shape 可能呈現 -1 或 0
    // （shapeRange 下界，如 NMS 列數 (0,-1)）；與
    // Detector.validateInterface 同規則，實際形狀在
    // syntheticInference 再驗。深度固定形狀不接受 0。
    let zeroFlexible = !expect.isDepth
    if shape.contains(where: {
        $0 < -1 || ($0 == 0 && !zeroFlexible)
    }) {
        fail("\(base): output '\(name)' has invalid shape \(shape)")
        return
    }
    if expect.isDepth {
        guard (2...4).contains(shape.count) else {
            fail("\(base): depth output '\(name)' rank \(shape.count) "
                + "shape \(shape), expected [H,W]/[1,H,W]/[1,1,H,W]")
            return
        }
        for dim in shape.dropLast(2) where dim != 1 && dim != -1 {
            fail("\(base): depth output '\(name)' leading dims must be 1, "
                + "shape \(shape)")
        }
        for dim in shape.suffix(2) where dim != expect.imageWidth && dim != -1 {
            fail("\(base): depth output '\(name)' spatial dims must be "
                + "\(expect.imageWidth), shape \(shape) (wrong imgsz?)")
        }
    } else if name == "coordinates" {
        if shape.count != 2
            || (shape.last != 4 && shape.last != -1
                && shape.last != 0) {
            fail("\(base): 'coordinates' shape \(shape), expected [N,4]")
        }
    } else if name == "confidence" {
        if shape.count != 2
            || (shape.last != 80 && shape.last != -1
                && shape.last != 0) {
            fail("\(base): 'confidence' shape \(shape), "
                + "expected [N,80] (COCO 80 classes)")
        }
    }
}

/// 非均勻非對稱合成圖案（BGRA）：左右亮度/色溫梯度 +
/// 垂直梯度 + 左上亮矩形 + 右下暗矩形，內容確定性。
/// 均勻灰圖下深度輸出本來就近常數，驗不出常數/塌陷
/// 輸出；非對稱圖案讓左右均值差異斷言（方向煙霧）
/// 有判讀意義。回 (B, G, R)。
func asymmetricSyntheticPattern(col: Int, row: Int,
                                width: Int, height: Int)
    -> (UInt8, UInt8, UInt8) {
    let nx = Double(col) / Double(max(width - 1, 1))
    let ny = Double(row) / Double(max(height - 1, 1))
    var r = 40 + 140 * (1 - nx) + 50 * ny
    var g = 30 + 90 * nx + 70 * (1 - ny)
    var b = 200 - 120 * nx - 40 * ny
    if nx >= 0.12 && nx < 0.38 && ny >= 0.18 && ny < 0.55 {
        r = 245; g = 230; b = 210   // 左上亮塊（近物替身）
    }
    if nx >= 0.62 && nx < 0.88 && ny >= 0.55 && ny < 0.88 {
        r = 15; g = 20; b = 35      // 右下暗塊
    }
    func clamp(_ v: Double) -> UInt8 {
        UInt8(min(max(v.rounded(), 0), 255))
    }
    return (clamp(b), clamp(g), clamp(r))
}

/// 深度方向煙霧斷言：左右三分之一均值皆有限、皆為正、
/// 相對差異 > 0.5%。只驗差異量不驗符號（合成亮度不
/// 決定近遠；inverse/metric 方向符號由錨定擬合 a>0
/// 把關，見 ci/test_depth_direction.py）。常數/塌陷
/// 輸出（權重損壞、輸出接錯常數頭）在此擋下。
func checkDepthDirectionSmoke(base: String, name: String,
                              leftMean: Double,
                              rightMean: Double) {
    let scale = max(abs(leftMean), abs(rightMean))
    if !leftMean.isFinite || !rightMean.isFinite
        || leftMean <= 0 || rightMean <= 0
        || scale <= 0
        || abs(leftMean - rightMean) <= 0.005 * scale {
        fail("\(base): depth output '\(name)' direction smoke "
            + "failed: leftMean=\(leftMean) "
            + "rightMean=\(rightMean); expected both finite, "
            + "both positive, and left/right relative "
            + "difference > 0.5% under the asymmetric "
            + "synthetic pattern (constant/collapsed depth?)")
    } else {
        print("[infer] \(base).\(name): direction smoke "
            + "leftMean=\(leftMean) rightMean=\(rightMean)")
    }
}

/// 合成推論：非對稱圖案 pixel buffer 餵 image 輸入，驗
/// 輸出形狀/有限性/深度方向煙霧。深度輸出名不限（恰一
/// 路 multiArray，bundled 為 var_1249），故以實際輸出
/// 集合逐路驗，不寫死名稱。
func syntheticInference(base: String, model: MLModel, expect: Expect) {
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
        nil, expect.imageWidth, expect.imageHeight,
        kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
    guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
        fail("\(base): CVPixelBufferCreate failed (\(status))")
        return
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    if let baseAddress = CVPixelBufferGetBaseAddress(buffer) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        // 非均勻非對稱圖案 + alpha=255；逐列填滿，確定性。
        for row in 0..<height {
            let rowPtr = baseAddress.advanced(by: row * bytesPerRow)
                .assumingMemoryBound(to: UInt8.self)
            for col in 0..<expect.imageWidth {
                let (b, g, r) = asymmetricSyntheticPattern(
                    col: col, row: row,
                    width: expect.imageWidth, height: height)
                rowPtr[col * 4] = b
                rowPtr[col * 4 + 1] = g
                rowPtr[col * 4 + 2] = r
                rowPtr[col * 4 + 3] = 255
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    let provider: MLDictionaryFeatureProvider
    do {
        // direct 路徑依 modelDescription 明填 NMS 契約
        // 門檻 iou=0.5/conf=0.25（與 Detector direct
        // 路徑一致；Vision 路徑無法明填靠打包 proto
        // 證據，殘留明示）。
        var dictionary: [String: MLFeatureValue] = [
            "image": MLFeatureValue(pixelBuffer: buffer),
        ]
        if base == "DepthPro2S" {
            // BGRA 合成圖 → fp16 planar RGB [1,3,360,640]
            guard let frame = try? MLMultiArray(
                    shape: [1, 3, 360, 640], dataType: .float16)
            else {
                fail("\(base): frame allocation failed")
                return
            }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            if let baseAddress =
                CVPixelBufferGetBaseAddress(buffer) {
                let rowBytes =
                    CVPixelBufferGetBytesPerRow(buffer)
                let src = baseAddress
                    .assumingMemoryBound(to: UInt8.self)
                let dst = frame.dataPointer.bindMemory(
                    to: UInt16.self, capacity: 3 * 640 * 360)
                let st = frame.strides.map { $0.intValue }
                for y in 0..<360 {
                    for x in 0..<640 {
                        let px = src + y * rowBytes + x * 4
                        let idx = y * st[2] + x * st[3]
                        dst[idx] = Float16(
                            Float(px[2]) / 255).bitPattern
                        dst[st[1] + idx] = Float16(
                            Float(px[1]) / 255).bitPattern
                        dst[2 * st[1] + idx] = Float16(
                            Float(px[0]) / 255).bitPattern
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            dictionary = ["frame":
                MLFeatureValue(multiArray: frame)]
        }
        let declaredInputs = model.modelDescription
            .inputDescriptionsByName
        if declaredInputs["iouThreshold"] != nil {
            dictionary["iouThreshold"] = MLFeatureValue(double: 0.5)
        }
        if declaredInputs["confidenceThreshold"] != nil {
            dictionary["confidenceThreshold"] =
                MLFeatureValue(double: 0.25)
        }
        provider = try MLDictionaryFeatureProvider(
            dictionary: dictionary)
    } catch {
        fail("\(base): feature provider failed: \(error)")
        return
    }
    let result: MLFeatureProvider
    do {
        result = base == "DepthPro2S"
            ? try model.prediction(
                from: provider, using: model.makeState())
            : try model.prediction(from: provider)
    } catch {
        fail("\(base): synthetic prediction failed: \(error)")
        return
    }
    let declared = model.modelDescription.outputDescriptionsByName
    if Set(result.featureNames) != Set(declared.keys) {
        fail("\(base): prediction outputs "
            + "\(result.featureNames.sorted()) != declared "
            + "\(declared.keys.sorted())")
    }
    if expect.imageOutput {
        guard let value = result.featureValue(for: "depth"),
              value.type == .image,
              let buf = value.imageBufferValue else {
            fail("\(base): prediction output 'depth' is not image")
            return
        }
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        if w != 518 || h != 392 {
            fail("\(base): depth image is \(w)x\(h), expected 518x392")
        }
        // DA2 相對 inverse depth 同做有限/正值/左右差異
        // 方向煙霧（格式鏡像 DepthEstimator.
        // relativeDepthValues 支援集；不支援格式真機亦
        // 拒載，CI 先擋）。
        guard CVPixelBufferLockBaseAddress(buf, .readOnly)
                == kCVReturnSuccess,
              let baseAddress = CVPixelBufferGetBaseAddress(buf)
        else {
            fail("\(base): depth image buffer not lockable")
            return
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buf)
        let format = CVPixelBufferGetPixelFormatType(buf)
        func pixel(_ x: Int, _ y: Int) -> Double? {
            let rowPtr = baseAddress.advanced(by: y * rowBytes)
            switch format {
            case kCVPixelFormatType_OneComponent16Half:
                return Double(Float(Float16(bitPattern:
                    rowPtr.assumingMemoryBound(to: UInt16.self)[x])))
            case kCVPixelFormatType_OneComponent32Float:
                return Double(rowPtr.assumingMemoryBound(
                    to: Float.self)[x])
            case kCVPixelFormatType_OneComponent8:
                return Double(rowPtr.assumingMemoryBound(
                    to: UInt8.self)[x]) / 255
            default:
                return nil
            }
        }
        var nonFinite = 0
        var positive = 0
        var leftSum = 0.0, rightSum = 0.0
        var leftCount = 0, rightCount = 0
        var unsupportedFormat = false
        for y in stride(from: 0, to: h, by: 2) {
            for x in 0..<w {
                guard let v = pixel(x, y) else {
                    unsupportedFormat = true
                    break
                }
                if !v.isFinite {
                    nonFinite += 1
                    continue
                }
                if v > 0 { positive += 1 }
                if x < w / 3 {
                    leftSum += v; leftCount += 1
                } else if x >= 2 * w / 3 {
                    rightSum += v; rightCount += 1
                }
            }
            if unsupportedFormat { break }
        }
        CVPixelBufferUnlockBaseAddress(buf, .readOnly)
        if unsupportedFormat {
            fail("\(base): depth image format \(format) "
                + "unsupported (expected OneComponent16Half/"
                + "32Float/8, mirroring DepthEstimator)")
            return
        }
        if nonFinite > 0 {
            fail("\(base): depth image has \(nonFinite) "
                + "non-finite sampled values")
        }
        if positive == 0 {
            fail("\(base): depth image has no positive values; "
                + "not a depth map")
        }
        if leftCount > 0 && rightCount > 0 {
            checkDepthDirectionSmoke(
                base: base, name: "depth",
                leftMean: leftSum / Double(leftCount),
                rightMean: rightSum / Double(rightCount))
        } else {
            fail("\(base): depth image left/right sampling empty")
        }
        print("[infer] \(base).depth: image \(w)x\(h) format=\(format)")
        return
    }
    var actualShapes: [String: [Int]] = [:]
    for name in result.featureNames.sorted() {
        guard let value = result.featureValue(for: name),
              value.type == .multiArray,
              let array = value.multiArrayValue else {
            fail("\(base): prediction output '\(name)' is not multiArray")
            continue
        }
        let shape = array.shape.map { $0.intValue }
        actualShapes[name] = shape
        checkShape(base: base, name: name, shape: shape,
                   expect: expect, declared: false)
        // 實際末維須恰為契約值（宣告彈性 0/-1 不算數）。
        if !expect.isDepth, shape.count == 2 {
            let want = name == "coordinates" ? 4 : 80
            if shape[1] != want {
                fail("\(base): output '\(name)' actual last dim "
                    + "\(shape[1]), expected \(want)")
            }
        }
        // 實際形狀須與宣告相符（宣告 -1 的彈性維度以實際正值驗）。
        if let constraint = declared[name]?.multiArrayConstraint {
            let declaredShape = constraint.shape.map { $0.intValue }
            if (!declaredShape.isEmpty
                    && declaredShape.count != shape.count)
                || zip(declaredShape, shape).contains(where: { pair in
                    pair.0 != -1 && pair.0 != 0 && pair.0 != pair.1
                }) {
                fail("\(base): output '\(name)' actual shape \(shape) "
                    + "!= declared \(declaredShape)")
            }
        }
        if array.count == 0 {
            // NMS 偵測在合成圖案上零偵測是合法的（[0,4]/[0,80]）；
            // 深度圖零元素不合法（形狀檢查已擋，此處再明示）。
            if expect.isDepth {
                fail("\(base): depth output '\(name)' has 0 elements")
            }
            print("[infer] \(base).\(name): shape=\(shape) count=0")
            continue
        }
        var nonFinite = 0
        var positive = 0
        var minValue = Double.greatestFiniteMagnitude
        var maxValue = -Double.greatestFiniteMagnitude
        for index in 0..<array.count {
            let v = array[index].doubleValue
            if !v.isFinite {
                nonFinite += 1
            } else {
                if v > 0 { positive += 1 }
                minValue = min(minValue, v)
                maxValue = max(maxValue, v)
            }
        }
        if nonFinite > 0 {
            fail("\(base): output '\(name)' has \(nonFinite)/\(array.count) "
                + "non-finite values (corrupt weights?)")
        }
        if expect.isDepth && positive == 0 {
            fail("\(base): depth output '\(name)' has no positive values "
                + "(min=\(minValue) max=\(maxValue)); not a depth map"
                + (expect.inverseDepth
                    ? " (inverse depth must have positive values, "
                        + "larger = nearer)"
                    : ""))
        }
        if expect.isDepth && shape.count >= 2 {
            // 左右三分之一均值方向煙霧（抽樣每 4 列/行；
            // 以 indices 下標讀，尊重 strides，不假設
            // 連續佈局）。形狀已由 checkShape 把關
            // （DA3 恰 [1,504,504]、YOLO 深度末兩維恰
            // 768）；領先維皆 1，索引補 0。
            let outH = shape[shape.count - 2]
            let outW = shape[shape.count - 1]
            var leftSum = 0.0, rightSum = 0.0
            var leftCount = 0, rightCount = 0
            if outH > 0 && outW >= 3 {
                let leading = [NSNumber](
                    repeating: 0, count: shape.count - 2)
                for y in stride(from: 0, to: outH, by: 4) {
                    for x in stride(from: 0, to: outW, by: 4)
                    where x < outW / 3 || x >= 2 * outW / 3 {
                        let v = array[leading + [NSNumber(value: y),
                                                  NSNumber(value: x)]]
                            .doubleValue
                        if !v.isFinite { continue }
                        if x < outW / 3 {
                            leftSum += v; leftCount += 1
                        } else {
                            rightSum += v; rightCount += 1
                        }
                    }
                }
            }
            if leftCount > 0 && rightCount > 0 {
                checkDepthDirectionSmoke(
                    base: base, name: name,
                    leftMean: leftSum / Double(leftCount),
                    rightMean: rightSum / Double(rightCount))
            } else {
                fail("\(base): depth output '\(name)' "
                    + "left/right sampling empty (shape \(shape))")
            }
        }
        print("[infer] \(base).\(name): shape=\(shape) "
            + "count=\(array.count) min=\(minValue) max=\(maxValue)")
    }
    if !expect.isDepth {
        // 兩路實際列數 N 必須相等且 <= 4096：宣告形狀彈性
        // （-1/0）時介面檢查證明不了，逐路形狀檢查也看不到
        // 跨路不一致；N 不等代表 NMS 配對壞掉、N 爆量代表
        // NMS 未烘入/參數錯，都要在 archive 前擋下。
        let coordShape = actualShapes["coordinates"]
        let confShape = actualShapes["confidence"]
        if let coordShape, let confShape,
           coordShape.count == 2, confShape.count == 2 {
            if coordShape[0] != confShape[0] {
                fail("\(base): actual row counts differ "
                    + "coordinates=\(coordShape) "
                    + "confidence=\(confShape) "
                    + "(nms output contract broken)")
            }
            for (name, shape) in [("coordinates", coordShape),
                                  ("confidence", confShape)]
            where shape[0] < 0 || shape[0] > 4096 {
                fail("\(base): output '\(name)' actual row count "
                    + "\(shape[0]) outside 0...4096 "
                    + "(shape \(shape))")
            }
        } else {
            fail("\(base): actual coordinates/confidence shapes "
                + "missing or not rank-2 "
                + "(coordinates=\(String(describing: coordShape)) "
                + "confidence=\(String(describing: confShape)))")
        }
    }
}

let paths = Array(CommandLine.arguments.dropFirst())
// 恰五顆都必須驗、不得重複或缺席：少給一顆就放行等於
// 那顆沒驗（DA3 漏給時 inverse-depth 契約完全沒把關）。
let bases = paths.map {
    URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
}
if expects.count != 6 {
    fail("expects table must define exactly 6 models, "
        + "found \(expects.count): \(expects.keys.sorted())")
}
if Set(bases) != Set(expects.keys) || bases.count != 6 {
    fail("expected exactly 6 model paths (YOLO26n, YOLO26nDepth, "
        + "DepthAnythingV2SmallF16, DepthAnythingV3Small, "
        + "DepthPro2B, DepthPro2S), "
        + "got \(bases)")
}

for path in paths {
    let url = URL(fileURLWithPath: path)
    let base = url.deletingPathExtension().lastPathComponent
    guard let expect = expects[base] else {
        fail("unknown model '\(base)' (\(path)); no I/O expectation defined")
        continue
    }
    let failuresBefore = failures
    let model: MLModel
    var compiledTempURL: URL?
    do {
        // .mlpackage/.mlmodel 必須先 compileModel 編成 .mlmodelc，
        // MLModel(contentsOf:) 只接受編譯後產物（與 App 端
        // Detector/DepthEstimator 載入路徑一致）；.mlmodelc 直接載入。
        // CPU only：合成推論求可重現，且 macOS runner 無 ANE 保證。
        let config = MLModelConfiguration()
        // CI 合成推論：深度走 GPU 求 runner 可跑（App 端
        // v1.54 深度 ANE、S 例外 GPU）；偵測 cpuOnly。
        config.computeUnits = base == "YOLO26n"
            ? .cpuOnly : .cpuAndGPU
        if base == "DepthPro2S" {
            config.functionName = "res_640x360"
        }
        let loadURL: URL
        if ["mlpackage", "mlmodel"].contains(url.pathExtension) {
            loadURL = try MLModel.compileModel(at: url)
            compiledTempURL = loadURL
        } else if url.pathExtension == "mlmodelc" {
            loadURL = url
        } else {
            fail("\(base): unsupported model extension "
                + "'\(url.pathExtension)' (\(path)); "
                + "expected .mlpackage/.mlmodel/.mlmodelc")
            continue
        }
        model = try MLModel(contentsOf: loadURL, configuration: config)
    } catch {
        fail("\(base): compile/load failed: \(error)")
        if let compiledTempURL {
            try? FileManager.default.removeItem(at: compiledTempURL)
        }
        continue
    }
    defer {
        if let compiledTempURL {
            try? FileManager.default.removeItem(at: compiledTempURL)
        }
    }
    let desc = model.modelDescription
    let inputs = desc.inputDescriptionsByName
    let outputs = desc.outputDescriptionsByName
    print("[io] \(base): inputs=\(inputs.keys.sorted()) "
        + "outputs=\(outputs.keys.sorted())")
    // 恰一路 image 輸入（S 為 frame multiArray）、
    // 無必填非 image 輸入（與 Swift 端一致）。
    let imageInputs = inputs.filter { $0.value.type == .image }
    if base == "DepthPro2S" {
        if Set(inputs.keys) != ["frame"]
            || inputs["frame"]?.type != .multiArray
            || inputs["frame"]?.multiArrayConstraint?
                .shape.map({ $0.intValue }) != [1, 3, 360, 640]
            || inputs["frame"]?.multiArrayConstraint?
                .dataType != .float16 {
            fail("\(base): expected exactly frame fp16 "
                + "[1,3,360,640], found \(inputs.keys.sorted())")
        }
    } else if imageInputs.count != 1 {
        fail("\(base): expected exactly 1 image input, "
            + "found \(imageInputs.keys.sorted())")
    }
    for (name, input) in inputs
    where input.type != .image && !input.isOptional
        && !(base == "DepthPro2S" && name == "frame") {
        fail("\(base): required non-image input '\(name)' "
            + "would never be filled by the app")
    }
    if base == "YOLO26n" {
        // NMS 契約：輸入恰 image+iouThreshold+
        // confidenceThreshold，兩門檻須存在、optional、
        // .double（bundled 實檔查證 double+optional；
        // 烘入預設值 iou=0.5/conf=0.25 由 convert/
        // model_pack/verify_models 解析 pipeline proto
        // 精確斷言，此處 CoreML 本體驗介面型別）。
        if Set(inputs.keys) != ["image", "iouThreshold",
                                "confidenceThreshold"] {
            fail("\(base): inputs \(inputs.keys.sorted()), "
                + "expected exactly [confidenceThreshold, "
                + "image, iouThreshold]")
        }
        for name in ["iouThreshold", "confidenceThreshold"] {
            guard let input = inputs[name] else {
                fail("\(base): NMS input '\(name)' missing")
                continue
            }
            if !input.isOptional || input.type != .double {
                fail("\(base): NMS input '\(name)' must be "
                    + "optional double, found type "
                    + "\(input.type.rawValue) optional "
                    + "\(input.isOptional)")
            }
        }
    }
    if base == "DepthAnythingV2SmallF16" {
        // V2 介面收緊對齊 DepthEstimator：輸入恰一路名
        // image、必填、constraint 恰 518x392、pixel
        // format 0 或四種 32-bit 四通道；輸出恰一路名
        // depth、image、恰 518x392、OneComponent8/
        // 16Half/32Float。Bundled spec：in 518x392 RGB、
        // out 518x392 GRAYSCALE_FLOAT16。
        if Set(inputs.keys) != ["image"] {
            fail("\(base): inputs \(inputs.keys.sorted()), "
                + "expected exactly [image]")
        }
        if let image = inputs["image"] {
            if image.isOptional {
                fail("\(base): image input must be required")
            }
            if let constraint = image.imageConstraint {
                let supported: [OSType] = [
                    0, kCVPixelFormatType_32BGRA,
                    kCVPixelFormatType_32ARGB,
                    kCVPixelFormatType_32RGBA,
                    kCVPixelFormatType_32ABGR]
                if !supported.contains(constraint.pixelFormatType) {
                    fail("\(base): image input pixel format "
                        + "\(constraint.pixelFormatType), expected "
                        + "0 or 32-bit four-channel")
                }
            } else {
                fail("\(base): image input has no imageConstraint")
            }
        }
        if Set(outputs.keys) != ["depth"] {
            fail("\(base): outputs \(outputs.keys.sorted()), "
                + "expected exactly [depth]")
        }
        if let depth = outputs["depth"] {
            if depth.type != .image {
                fail("\(base): output 'depth' is not image")
            } else if let constraint = depth.imageConstraint {
                if constraint.pixelsWide != 518
                    || constraint.pixelsHigh != 392 {
                    fail("\(base): output 'depth' is "
                        + "\(constraint.pixelsWide)x"
                        + "\(constraint.pixelsHigh), expected "
                        + "exactly 518x392")
                }
                let supported: [OSType] = [
                    kCVPixelFormatType_OneComponent8,
                    kCVPixelFormatType_OneComponent16Half,
                    kCVPixelFormatType_OneComponent32Float]
                if !supported.contains(constraint.pixelFormatType) {
                    fail("\(base): output 'depth' pixel format "
                        + "\(constraint.pixelFormatType), expected "
                        + "OneComponent8/16Half/32Float")
                }
            } else {
                fail("\(base): output 'depth' has no "
                    + "imageConstraint")
            }
        }
    }
    if base == "DepthPro2S" {
        // frame 形狀已驗，不走 image 尺寸檢查。
    } else if let image = inputs["image"], image.type == .image,
       let constraint = image.imageConstraint {
        if constraint.pixelsWide != expect.imageWidth
            || constraint.pixelsHigh != expect.imageHeight {
            fail("\(base): image input is "
                + "\(constraint.pixelsWide)x\(constraint.pixelsHigh), "
                + "expected \(expect.imageWidth)x\(expect.imageHeight) "
                + "(wrong imgsz?)")
        }
    } else {
        fail("\(base): image input 'image' missing "
            + "(inputs: \(inputs.keys.sorted()))")
    }
    let arrayOutputs = outputs.filter { $0.value.type == .multiArray }
    var check: [(String, MLFeatureDescription)] = []
    if expect.singleArrayOutput {
        // 深度：恰一路 multiArray、名稱不限（bundled 為 var_1249），
        // 且不得有其他輸出（Swift 端多一路即拒載）。
        if outputs.count != 1 || arrayOutputs.count != 1 {
            fail("\(base): expected exactly 1 multiArray output "
                + "(any name, e.g. var_1249), found outputs "
                + "\(outputs.keys.sorted())")
        }
        check = arrayOutputs.map { ($0.key, $0.value) }
    } else {
        if Set(outputs.keys) != Set(expect.namedOutputs) {
            fail("\(base): outputs \(outputs.keys.sorted()), expected "
                + "exactly \(expect.namedOutputs.sorted())")
        }
        check = expect.namedOutputs.compactMap { name in
            outputs[name].map { (name, $0) }
        }
        let rowCounts = Set(check.compactMap {
            $0.1.multiArrayConstraint?.shape.first?.intValue
        }.filter { $0 > 0 })
        if rowCounts.count > 1 {
            fail("\(base): coordinates/confidence row counts differ "
                + "\(rowCounts.sorted()) (nms output contract broken)")
        }
    }
    if !expect.isDepth && !expect.imageOutput {
        // classLabels 恰為 COCO 80 順序（Detector 載入契約）：
        // 缺失/非字串/數量或順序不符都在 archive 前擋下，
        // 不等真機拒載失明。深度模型不驗標籤（無此契約）。
        // 與 Detector 同讀法：整體 cast，非字串元素即不符
        // （compactMap 丟棄非字串會讓 CI 過、真機拒）。
        var labels = desc.classLabels as? [String]
        if labels == nil || labels?.isEmpty == true {
            // mlProgram 模型 classLabels 可能為 nil，改驗
            // creator metadata names（與 Detector 同規則）。
            if let creator = desc.metadata[.creatorDefinedKey]
                    as? [String: String],
               let names = creator["names"] {
                var parsed: [String] = []
                var rest = Substring(names)
                var ok = true
                while let colon = rest.firstIndex(of: ":") {
                    let keyText = rest[..<colon]
                        .filter { $0.isNumber }
                    guard let key = Int(keyText),
                          key == parsed.count
                    else { ok = false; break }
                    let afterColon =
                        rest[rest.index(after: colon)...]
                    guard let open = afterColon
                            .firstIndex(of: "'")
                    else { ok = false; break }
                    let after = afterColon[
                        afterColon.index(after: open)...]
                    guard let close = after.firstIndex(of: "'")
                    else { ok = false; break }
                    parsed.append(String(after[..<close]))
                    rest = after[after.index(after: close)...]
                }
                if ok { labels = parsed }
            }
        }
        if let labels, labels.count == expectedClassLabels.count {
            let normalized = labels.map {
                $0.lowercased()
                    .trimmingCharacters(in: .whitespaces)
            }
            if normalized != expectedClassLabels {
                let firstDiff = zip(normalized, expectedClassLabels)
                    .enumerated()
                    .first { $0.element.0 != $0.element.1 }
                fail("\(base): classLabels not COCO-80 in order "
                    + "(first mismatch at index "
                    + "\(firstDiff?.offset ?? -1): got "
                    + "'\(firstDiff?.element.0 ?? "?")', expected "
                    + "'\(firstDiff?.element.1 ?? "?")'); Detector "
                    + "would reject this model on device")
            } else {
                print("[io] \(base): classLabels COCO-80 in order")
            }
        } else {
            fail("\(base): classLabels missing/not strings/count "
                + "\(desc.classLabels?.count ?? -1), expected COCO-80 "
                + "in order; Detector would reject this model "
                + "on device")
        }
    }
    for (name, output) in check where !expect.imageOutput {
        guard output.type == .multiArray,
              let constraint = output.multiArrayConstraint else {
            fail("\(base): output '\(name)' is \(output.type), "
                + "expected multiArray")
            continue
        }
        if ![.float16, .float32, .double].contains(constraint.dataType) {
            fail("\(base): output '\(name)' dataType "
                + "\(constraint.dataType.rawValue) is not float")
        }
        checkShape(base: base, name: name,
                   shape: constraint.shape.map { $0.intValue },
                   expect: expect, constraint: constraint)
    }
    // 介面全過才推論（介面已錯時推論結果無判讀意義，且可能因
    // 輸入形狀不符丟例外掩蓋真正的介面錯誤）。
    if failures == failuresBefore {
        syntheticInference(base: base, model: model, expect: expect)
    } else {
        print("[infer] \(base): skipped, interface checks failed")
    }
}

if failures > 0 {
    print("::error::model I/O verification failed (\(failures) problem(s))")
    exit(1)
}
print("Model I/O verified (exactly 6 models; interface + "
    + "COCO-80 classLabels order + asymmetric synthetic "
    + "inference finite/shaped/positive depth with "
    + "left/right direction smoke; DA3 depth_inv exactly "
    + "[1,504,504] inverse depth)")
