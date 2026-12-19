import CryptoKit
import Foundation

/// 熱更新（遊戲式內部更新）：原生殼很少更新，介面文案/模型/參數走熱更新包，
/// 避免每次改 bug 都要重簽重裝。
///
/// 邊界（Apple Guideline 2.5.2）：熱更新包只放**資源與資料**——
/// 介面版面/文案、模型檔、受上下限驗證的參數。
/// 禁止：可執行程式碼、任意 JS 警告邏輯、改變 App 功能的下載內容。
/// 警告決策（safetyGate/等級/方向）永遠在原生殼內，熱更新碰不到。
///
/// manifest.json 格式（靜態 HTTPS 託管即可）：
/// {
///   "version": "2026.12.20-1",
///   "minShellVersion": "1.0",
///   "files": [
///     {"path": "model/YOLOX-Tiny.mlpackage.zip",
///      "sha256": "<hex>", "size": 20971520}
///   ],
///   "parameters": {"vehicleNightThreshold": 0.60},
///   "signature": "<base64 Ed25519 簽章，簽 version+files+parameters 的 canonical JSON>"
/// }
///
/// 驗證鏈（任一步失敗 → 整包丟棄、維持現行版，絕不半套用）：
/// 1. HTTPS 下載 manifest → Ed25519 公鑰驗簽（私鑰離線保存，App 只放公鑰）
/// 2. minShellVersion 相容檢查；version 必須比現行新（防降版攻擊）
/// 3. 逐檔下載 → size + SHA-256 驗證
/// 4. 參數逐項上下限驗證（白名單外參數直接拒絕整包）
/// 5. 寫入閒置槽（A/B），全部成功才切換 active 指標；偵測進行中不啟用，
///    下次啟動/停止偵測時才生效
/// 6. 啟用後健康檢查失敗（模型載入失敗等）→ 自動回退上一槽
struct HotUpdateManifest: Codable {
    struct FileEntry: Codable {
        var path: String
        var sha256: String
        var size: Int
    }
    var version: String
    var minShellVersion: String
    var files: [FileEntry]
    var parameters: [String: Double]
    var signature: String   // base64
}

enum HotUpdateError: Error {
    case badSignature
    case incompatibleShell
    case notNewer
    case hashMismatch(String)
    case parameterOutOfRange(String)
    case downloadFailed
}

final class HotUpdater {
    /// 參數白名單與上下限：熱更新只能在這個範圍內調參。
    /// 新增參數必須改原生殼（重新簽名），這是刻意的。
    static let parameterBounds: [String: ClosedRange<Double>] = [
        "vehicleNightThreshold": 0.40...0.80,
        "personThreshold": 0.30...0.70,
        "dangerTtcSeconds": 1.2...2.5,
        "cautionTtcSeconds": 2.0...4.5,
    ]

    /// Ed25519 公鑰（施工：產生金鑰對後填入；私鑰離線保存，勿進 repo/聊天）。
    private let publicKeyBase64 = "REPLACE_WITH_ED25519_PUBLIC_KEY_BASE64"
    private let manifestURL: URL
    private let shellVersion: String

    init(manifestURL: URL, shellVersion: String) {
        self.manifestURL = manifestURL
        self.shellVersion = shellVersion
    }

    // MARK: - A/B 槽目錄（Application Support/HotUpdate/slotA|slotB）
    private func slotURL(_ slot: String) throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        return base.appendingPathComponent("HotUpdate/\(slot)", isDirectory: true)
    }

    private var activeSlot: String {
        get { UserDefaults.standard.string(forKey: "hotUpdate.activeSlot") ?? "slotA" }
        set { UserDefaults.standard.set(newValue, forKey: "hotUpdate.activeSlot") }
    }
    private var activeVersion: String {
        get { UserDefaults.standard.string(forKey: "hotUpdate.activeVersion") ?? "bundled" }
        set { UserDefaults.standard.set(newValue, forKey: "hotUpdate.activeVersion") }
    }

    /// 檢查並套用更新。回傳新版本號；無更新/驗證失敗回 nil（維持現行版）。
    /// 呼叫時機：App 啟動或停止偵測時，禁止偵測進行中切換。
    func checkAndApply() async -> String? {
        do {
            let manifest = try await downloadManifest()
            try verify(manifest)
            let targetSlot = activeSlot == "slotA" ? "slotB" : "slotA"
            try await downloadFiles(manifest, into: targetSlot)
            // 全部驗證通過才切換指標（原子性靠 UserDefaults 單值寫入）
            activeSlot = targetSlot
            activeVersion = manifest.version
            return manifest.version
        } catch {
            return nil   // 施工：記錄原因供 debug 顯示，不打擾使用者
        }
    }

    /// 健康檢查失敗時回退上一槽（模型載入失敗、參數異常等）。
    func rollback() {
        activeSlot = activeSlot == "slotA" ? "slotB" : "slotA"
        // 施工：activeVersion 一併回退至該槽記錄的版本
    }

    // MARK: - 驗證
    private func downloadManifest() async throws -> HotUpdateManifest {
        let (data, response) = try await URLSession.shared.data(from: manifestURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw HotUpdateError.downloadFailed
        }
        return try JSONDecoder().decode(HotUpdateManifest.self, from: data)
    }

    private func verify(_ manifest: HotUpdateManifest) throws {
        // 1. 簽章：對 canonical 內容驗 Ed25519
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: manifest.signature),
              publicKey.isValidSignature(signature, for: canonicalData(manifest))
        else { throw HotUpdateError.badSignature }

        // 2. 相容與防降版
        guard shellVersion >= manifest.minShellVersion else {
            throw HotUpdateError.incompatibleShell
        }
        guard activeVersion == "bundled" || manifest.version > activeVersion else {
            throw HotUpdateError.notNewer
        }

        // 3. 參數白名單 + 上下限
        for (key, value) in manifest.parameters {
            guard let bounds = Self.parameterBounds[key], bounds.contains(value) else {
                throw HotUpdateError.parameterOutOfRange(key)
            }
        }
    }

    /// 簽章涵蓋的 canonical 內容（施工：與簽發端約定同一序列化方式，
    /// 例：sortedKeys JSON 且不含 signature 欄位）。
    private func canonicalData(_ manifest: HotUpdateManifest) -> Data {
        var copy = manifest
        copy.signature = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(copy)) ?? Data()
    }

    private func downloadFiles(_ manifest: HotUpdateManifest,
                               into slot: String) async throws {
        let dir = try slotURL(slot)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for file in manifest.files {
            // 路徑穿越防護：只允許槽內相對路徑
            guard !file.path.contains(".."), !file.path.hasPrefix("/") else {
                throw HotUpdateError.hashMismatch(file.path)
            }
            let url = manifestURL.deletingLastPathComponent()
                .appendingPathComponent(file.path)
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  data.count == file.size else {
                throw HotUpdateError.downloadFailed
            }
            let digest = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }.joined()
            guard digest == file.sha256.lowercased() else {
                throw HotUpdateError.hashMismatch(file.path)
            }
            let dest = dir.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        }
    }
}
