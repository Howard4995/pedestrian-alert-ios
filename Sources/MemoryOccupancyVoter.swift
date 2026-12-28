import Foundation

/// 空間記憶顯示用佔用投票。只穩定畫面，不進警告。
/// 一格要連續 `appearFrames` 包都佔用才顯示；已顯示的格子
/// 要連續 `disappearFrames` 包都空白才拿掉。單包閃爍不會上畫面。
struct MemoryOccupancyVoter {
    static let appearFrames: UInt8 = 2
    static let disappearFrames: UInt8 = 2

    private var width = 0
    private var height = 0
    private var shownOcc: [UInt8] = []
    private var shownHeight: [UInt8] = []
    private var occupiedRun: [UInt8] = []
    private var emptyRun: [UInt8] = []
    private var lastOcc: [UInt8] = []
    private var lastHeight: [UInt8] = []
    private var hasHeight = false

    mutating func reset() {
        width = 0
        height = 0
        shownOcc = []
        shownHeight = []
        occupiedRun = []
        emptyRun = []
        lastOcc = []
        lastHeight = []
        hasHeight = false
    }

    /// 吃進這一包原始佔用／高度，回傳投票後的顯示柵格。
    mutating func apply(
        occupancy: Data, heightGrid: Data?, width gw: Int, height gh: Int
    ) -> (occupancy: Data, height: Data?) {
        let count = gw * gh
        guard gw > 0, gh > 0, occupancy.count == count else {
            reset()
            return (occupancy, heightGrid)
        }
        let incomingHeight = heightGrid?.count == count ? heightGrid : nil
        if gw != width || gh != height
            || shownOcc.count != count
            || (incomingHeight != nil) != hasHeight {
            resetStorage(width: gw, height: gh, count: count,
                         hasHeight: incomingHeight != nil)
        }

        occupancy.withUnsafeBytes { rawOcc in
            let occ = rawOcc.bindMemory(to: UInt8.self)
            if let incomingHeight {
                incomingHeight.withUnsafeBytes { rawH in
                    let heights = rawH.bindMemory(to: UInt8.self)
                    vote(occ: occ, heights: heights, count: count)
                }
            } else {
                vote(occ: occ, heights: nil, count: count)
            }
        }

        let votedOcc = Data(shownOcc)
        let votedHeight = hasHeight ? Data(shownHeight) : nil
        return (votedOcc, votedHeight)
    }

    private mutating func resetStorage(
        width gw: Int, height gh: Int, count: Int, hasHeight nextHasHeight: Bool
    ) {
        width = gw
        height = gh
        hasHeight = nextHasHeight
        shownOcc = [UInt8](repeating: 0, count: count)
        shownHeight = [UInt8](repeating: 0, count: count)
        occupiedRun = [UInt8](repeating: 0, count: count)
        emptyRun = [UInt8](repeating: 0, count: count)
        lastOcc = [UInt8](repeating: 0, count: count)
        lastHeight = [UInt8](repeating: 0, count: count)
    }

    private mutating func vote(
        occ: UnsafeBufferPointer<UInt8>,
        heights: UnsafeBufferPointer<UInt8>?,
        count: Int
    ) {
        for i in 0..<count {
            if occ[i] > 0 {
                emptyRun[i] = 0
                if occupiedRun[i] < 255 { occupiedRun[i] += 1 }
                lastOcc[i] = occ[i]
                if let heights { lastHeight[i] = heights[i] }
                if shownOcc[i] == 0,
                   occupiedRun[i] >= Self.appearFrames {
                    shownOcc[i] = lastOcc[i]
                    shownHeight[i] = lastHeight[i]
                } else if shownOcc[i] > 0 {
                    shownOcc[i] = lastOcc[i]
                    shownHeight[i] = lastHeight[i]
                }
            } else {
                occupiedRun[i] = 0
                if emptyRun[i] < 255 { emptyRun[i] += 1 }
                if shownOcc[i] > 0,
                   emptyRun[i] >= Self.disappearFrames {
                    shownOcc[i] = 0
                    shownHeight[i] = 0
                    lastOcc[i] = 0
                    lastHeight[i] = 0
                }
            }
        }
    }
}
