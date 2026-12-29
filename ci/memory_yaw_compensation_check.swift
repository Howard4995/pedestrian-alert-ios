import Foundation

// CI／本機 harness：與 Sources/MemoryYawCompensator.swift
// 一起以 swiftc 編譯後執行，驗證空間記憶補幀的轉角符號
// 與凍結保護。座標：記憶點存 (lat, h, -fwd)，x 右、
// z 向後；使用者右轉時前方牆必須移到左邊（lat 變負）。
//
//   swiftc Sources/MemoryYawCompensator.swift \
//     ci/memory_yaw_compensation_check.swift \
//     -o /tmp/memory_yaw_check && /tmp/memory_yaw_check
@main
struct MemoryYawCompensationCheck {
    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(
            Data("FAIL: \(message)\n".utf8))
        exit(1)
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    static func main() {
        // 直立 portrait：裝置 y 朝上，up = +y。右轉
        // （由上往下看順時針）角速度向量朝下，ωy < 0。
        // 0.5 rad/s 右轉 100ms（一個 CGM1 間隔）。
        var right = MemoryYawCompensator()
        right.notePacketArrival(at: 10.0)
        right.integrate(gyroX: 0, gyroY: -0.5, gyroZ: 0,
                        upX: 0, upY: 1, upZ: 0, at: 10.0)
        right.integrate(gyroX: 0, gyroY: -0.5, gyroZ: 0,
                        upX: 0, upY: 1, upZ: 0, at: 10.1)
        expect(abs(right.integralRad - (-0.05)) < 1e-9,
               "right turn integral must be -0.05, got \(right.integralRad)")
        expect(abs(right.displayRotationRad - 0.05) < 1e-9,
               "display rotation must be +0.05")
        // 前方 5m 牆 (lat 0, z -5) 套 RotY(-integral) 後
        // lat 變負（左移）、fwd = -z 略縮。
        let wall = MemoryYawCompensator.rotateXZ(
            x: 0, z: -5, angleRad: right.displayRotationRad)
        expect(wall.x < -0.24 && wall.x > -0.26,
               "wall must move left to lat~-0.25, got \(wall.x)")
        expect(abs(-wall.z - 5 * cos(0.05)) < 1e-9,
               "wall fwd must be 5*cos(0.05), got \(-wall.z)")

        // 左轉對稱：牆右移。
        var left = MemoryYawCompensator()
        left.notePacketArrival(at: 20.0)
        left.integrate(gyroX: 0, gyroY: 0.5, gyroZ: 0,
                       upX: 0, upY: 1, upZ: 0, at: 20.0)
        left.integrate(gyroX: 0, gyroY: 0.5, gyroZ: 0,
                       upX: 0, upY: 1, upZ: 0, at: 20.1)
        let wallL = MemoryYawCompensator.rotateXZ(
            x: 0, z: -5, angleRad: left.displayRotationRad)
        expect(wallL.x > 0.24, "left turn wall must move right")

        // 傾斜持機：up 不沿裝置軸，投影仍取 ω·up。
        // up=(0,0.8,0.6)，ω=(0,-0.4,-0.3) 為繞 up 的
        // -0.5 rad/s（右轉），100ms 積分 -0.05。
        var tilted = MemoryYawCompensator()
        tilted.notePacketArrival(at: 30.0)
        tilted.integrate(gyroX: 0, gyroY: -0.4, gyroZ: -0.3,
                         upX: 0, upY: 0.8, upZ: 0.6, at: 30.0)
        tilted.integrate(gyroX: 0, gyroY: -0.4, gyroZ: -0.3,
                         upX: 0, upY: 0.8, upZ: 0.6, at: 30.1)
        expect(abs(tilted.integralRad - (-0.05)) < 1e-9,
               "tilted projection integral -0.05, got \(tilted.integralRad)")

        // >150ms 無新封包凍結：10.0 到達，持續右轉到
        // 11.0 也只積分到 10.15（0.15s * -0.5 = -0.075）。
        var frozen = MemoryYawCompensator()
        frozen.notePacketArrival(at: 40.0)
        var t = 40.0
        while t <= 41.0 {
            frozen.integrate(gyroX: 0, gyroY: -0.5, gyroZ: 0,
                             upX: 0, upY: 1, upZ: 0, at: t)
            t += 0.01
        }
        expect(abs(frozen.integralRad - (-0.075)) < 1e-9,
               "freeze at 150ms: integral -0.075, got \(frozen.integralRad)")

        // 新封包歸零校正；reset 後不積分。
        frozen.notePacketArrival(at: 50.0)
        expect(frozen.integralRad == 0, "new packet zeroes integral")
        frozen.reset()
        frozen.integrate(gyroX: 0, gyroY: -0.5, gyroZ: 0,
                         upX: 0, upY: 1, upZ: 0, at: 50.0)
        frozen.integrate(gyroX: 0, gyroY: -0.5, gyroZ: 0,
                         upX: 0, upY: 1, upZ: 0, at: 50.1)
        expect(frozen.integralRad == 0, "reset stops integration")

        // up 向量：直立靜止 accel=(0,-1,0)（重力朝 -y）
        // → up=+y；模長離譜回 nil。
        let up = MemoryYawCompensator.upVector(
            accelX: 0, accelY: -1, accelZ: 0)
        expect(up != nil && abs(up!.y - 1) < 1e-9,
               "upright up must be +y")
        expect(MemoryYawCompensator.upVector(
            accelX: 0, accelY: -3, accelZ: 0) == nil,
               "implausible accel magnitude rejected")

        // 平移補幀：1.4m/s × 100ms = 0.14m，前方 5m 牆
        // z=-5 推到 -4.86（fwd 5 -> 4.86，往身後移）。
        let push = MemoryYawCompensator.translationM(
            speedMps: 1.4, elapsedSec: 0.1)
        expect(abs(push - 0.14) < 1e-9,
               "translation 0.14m, got \(push)")
        expect(abs((-5 + push) - (-4.86)) < 1e-9,
               "wall fwd must shrink to 4.86")
        // 速度 0／nil／靜止門檻下不移。
        expect(MemoryYawCompensator.translationM(
            speedMps: 0, elapsedSec: 0.1) == 0,
               "zero speed no translation")
        expect(MemoryYawCompensator.translationM(
            speedMps: nil, elapsedSec: 0.1) == 0,
               "no speed estimate no translation")
        expect(MemoryYawCompensator.translationM(
            speedMps: 0.1, elapsedSec: 0.1) == 0,
               "stationary speed no translation")
        // 封頂：6m/s 尖峰 × 150ms = 0.9m -> 封頂 0.25m。
        expect(MemoryYawCompensator.translationM(
            speedMps: 6, elapsedSec: 0.15) == 0.25,
               "translation capped at 0.25m")
        // >150ms 凍結：dt 封頂 0.15，1m/s 只推 0.15m。
        expect(abs(MemoryYawCompensator.translationM(
            speedMps: 1, elapsedSec: 10) - 0.15) < 1e-9,
               "translation dt frozen at 150ms")

        print("Memory yaw compensation OK "
            + "(right turn -> wall left, freeze 150ms, "
            + "forward -> wall recedes, cap 0.25m)")
    }
}
