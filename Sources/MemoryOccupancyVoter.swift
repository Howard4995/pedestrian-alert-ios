import Foundation

/// 空間記憶顯示用佔用投票。只穩定畫面，不進警告。
/// 一格要連續 `appearFrames` 包都佔用才顯示；已顯示的格子
/// 要連續 `disappearFrames` 包都空白才拿掉。單包閃爍不會上畫面。
struct MemoryOccupancyVoter {
    let appearFrames: UInt8
    let disappearFrames: UInt8

    private var width = 0
    private var height = 0
    private var shownOcc: [UInt8] = []
    private var shownHeight: [UInt8] = []
    /// 未顯示時累計連續佔用幀數；已顯示時累計連續空白幀數。
    private var pendingRun: [UInt8] = []
    private var hasHeight = false

    init(appearFrames: UInt8 = 2, disappearFrames: UInt8 = 2) {
        self.appearFrames = max(1, appearFrames)
        self.disappearFrames = max(1, disappearFrames)
    }

    mutating func reset() {
        width = 0
        height = 0
        shownOcc = []
        shownHeight = []
        pendingRun = []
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
        let nextHasHeight = incomingHeight != nil
        if gw != width || gh != height || shownOcc.count != count {
            resetStorage(width: gw, height: gh, count: count,
                         hasHeight: nextHasHeight)
        } else if nextHasHeight != hasHeight {
            // 只切高度緩衝，已穩定的佔用與連續計數留下。
            hasHeight = nextHasHeight
            if nextHasHeight, shownHeight.count != count {
                shownHeight = [UInt8](repeating: 0, count: count)
            }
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
        pendingRun = [UInt8](repeating: 0, count: count)
    }

    private mutating func vote(
        occ: UnsafeBufferPointer<UInt8>,
        heights: UnsafeBufferPointer<UInt8>?,
        count: Int
    ) {
        let appear = appearFrames
        let disappear = disappearFrames
        for i in 0..<count {
            let value = occ[i]
            if shownOcc[i] == 0 {
                if value > 0 {
                    let next = pendingRun[i] &+ 1
                    if next >= appear {
                        shownOcc[i] = value
                        if let heights { shownHeight[i] = heights[i] }
                        pendingRun[i] = 0
                    } else {
                        pendingRun[i] = next
                    }
                } else {
                    pendingRun[i] = 0
                }
            } else if value > 0 {
                shownOcc[i] = value
                if let heights { shownHeight[i] = heights[i] }
                pendingRun[i] = 0
            } else {
                let next = pendingRun[i] &+ 1
                if next >= disappear {
                    shownOcc[i] = 0
                    shownHeight[i] = 0
                    pendingRun[i] = 0
                } else {
                    pendingRun[i] = next
                }
            }
        }
    }
}
