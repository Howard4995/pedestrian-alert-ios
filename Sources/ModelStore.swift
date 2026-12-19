import Foundation
import os

/// 模型下載式（與 UI/參數熱更新分開的模型通道）：
/// 首次連網下載雙模型到 Application Support/Models/<version>/，
/// 之後離線直接用下載版；bundle 內建模型永遠保留作備援
/// （下載版缺失/損壞/載入 smoke 失敗時 WarningEngine 退回
/// bundled，絕不因下載失敗變成無模型）。換模型 = 發新版
/// model manifest，不必重簽殼；UI 熱更新包仍不含模型
/// （HotUpdater.modelUpdateEnabled=false 不變，兩通道不混，
/// 避免 UI 試啟動健康確認連帶背書未 smoke 的模型）。
///
/// manifest 格式與熱更新完全相同（HotUpdateManifest：
/// version/minShellVersion/files/parameters/signature，
/// canonical 簽名字節同一規格），簽章用既有 hotupdate
/// Ed25519 公鑰（HotUpdater.publicKeyBase64），逐檔
/// SHA-256 + size。差別只在內容契約：files 恰為雙模型
/// .mlpackage 的 6 個檔案（見 expectedPaths）、parameters
/// 必須為空。打包工具：hotupdate/model_pack.py。
///
/// 託管：預設指向公開 dist repo 的 GitHub Release 資產
/// （原 repo Howard4995/pedestrian-alert-ios 為 private，
/// 其 release 資產未登入抓不到，故模型與 manifest 放公開
/// dist repo，原始碼維持 private）。Release 資產名不能含
/// "/"，故下載檔名為路徑把 "/" 換 "__" 的扁平名
/// （assetName(for:)），manifest 與資產同 release。
/// releases/latest/download/ 會 302 到 tag 再 302 到
/// release-assets.githubusercontent.com，RedirectGuard
/// 因此對 github.com manifest 額外放行該資產 host
/// （仍限 https；簽章+雜湊才是信任根，host 白名單只是
/// 防重導向去私網/任意站）。URL 可設定：UserDefaults
/// "modelStore.manifestURL" > Info.plist "ModelManifestURL"
/// > 預設；設定值不合 HotUpdater.isAllowedManifestURL
/// 一律 fail-closed 不下載，不偷偷退回預設來源。
///
/// 防降版：最高已見版號（簽章/殼相容/下限全過即記錄，
/// 下載失敗也算見過）+ 已裝版號，舊版 manifest 重播
/// 一律拒絕；同版同 canonical 雜湊且本機檔案損壞時
/// 允許重下修復，同版異內容拒絕（須升版號）。安裝保留
/// 目前版 + 上一版兩份，active 損壞時先退上一版下載版，
/// 再退 bundled。
enum ModelDownloadOutcome: Equatable {
    case notChecked
    /// 新版已下載、驗證、安裝（下次載入模型時生效；
    /// 呼叫端閒置時可立即 reload）。
    case installed(String)
    /// 伺服器版即本機已裝版且本機檔案重驗通過。
    case alreadyCurrent(String)
    case busy
    case disabled
    case invalidManifestURL
    case incompatibleShell(required: String, shell: String)
    case badSignature
    case invalidManifest
    case belowReplayFloor(String)
    /// 伺服器版低於本機曾見/曾裝最高版，或同版異內容。
    case replayBlocked(version: String, highestSeen: String)
    case downloadFailed
    case deadlineExceeded
    case verificationFailed
    case cancelled
}

struct DownloadedModels {
    var version: String
    var detectorURL: URL   // .../model/YOLO26n.mlpackage
    var depthURL: URL      // .../model/YOLO26nDepth.mlpackage
}

final class ModelStore {
    private static let log = Logger(
        subsystem: "pedestrian.native", category: "ModelStore")

    /// 預設託管：公開 dist repo 的最新 release 資產。
    /// dist repo 尚未建立/未發 release 時抓不到 →
    /// .downloadFailed，誠實維持下載版/bundled，不假裝。
    static let defaultManifestURLString =
        "https://github.com/Howard4995/pedestrian-alert-dist"
        + "/releases/latest/download/model-manifest.json"
    static let manifestURLOverrideKey = "modelStore.manifestURL"
    static let activeVersionKey = "modelStore.activeVersion"
    static let activeHashKey = "modelStore.activeCanonicalHash"
    static let previousVersionKey = "modelStore.previousVersion"
    static let highestSeenKey = "modelStore.highestSeenVersion"
    /// 雙模型約 15MB；慢速網路給 600 秒整體 deadline，
    /// 單一請求 30 秒無資料即逾時（session 設定）。
    static let overallDeadlineSeconds: TimeInterval = 600

    static let detectorPackagePath = "model/YOLO26n.mlpackage"
    static let depthPackagePath = "model/YOLO26nDepth.mlpackage"
    /// manifest files 恰此 6 檔（.mlpackage 目錄的完整內容，
    /// 與 ci/model_hashes.json 的 Models/ 清單對應）。
    static let expectedPaths: Set<String> = [
        "model/YOLO26n.mlpackage/Manifest.json",
        "model/YOLO26n.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "model/YOLO26n.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
        "model/YOLO26nDepth.mlpackage/Manifest.json",
        "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        "model/YOLO26nDepth.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
    ]

    /// Release 資產扁平名：路徑 "/" → "__"（打包工具同步）。
    static func assetName(for path: String) -> String {
        path.replacingOccurrences(of: "/", with: "__")
    }

    /// manifest URL 解析：UserDefaults 覆寫 > Info.plist
    /// ModelManifestURL > 預設公開 dist。任一設定值存在但
    /// 不合法回 nil（fail-closed，不退回其他來源）。
    static func resolvedManifestURL(
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main) -> URL? {
        let configured = defaults.string(forKey: manifestURLOverrideKey)
            ?? bundle.object(forInfoDictionaryKey: "ModelManifestURL")
                as? String
            ?? defaultManifestURLString
        guard let url = URL(string: configured),
              HotUpdater.isAllowedManifestURL(url) else { return nil }
        return url
    }

    /// 下載允許的 host 集合：manifest host 本身；github.com
    /// 另放行 release 資產重導向 host（見檔頭）。
    static func allowedHosts(for manifestURL: URL) -> Set<String> {
        guard let host = manifestURL.host?.lowercased(
            with: Locale(identifier: "en_US_POSIX")) else { return [] }
        var hosts: Set<String> = [host]
        if host == "github.com" {
            hosts.formUnion([
                "release-assets.githubusercontent.com",
                "objects.githubusercontent.com",
            ])
        }
        return hosts
    }

    // MARK: - 本機已裝模型（離線路徑）

    static func modelsBaseDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        let dir = base.appending(path: "Models",
                                 directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: dir.path) {
            let values = try dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true
            else { throw HotUpdateError.slotInvalid }
        }
        return dir
    }

    static func activeVersion(
        defaults: UserDefaults = .standard) -> String? {
        let version = defaults.string(forKey: activeVersionKey)
        guard let version,
              HotUpdater.packVersionKey(version) != nil
        else { return nil }
        return version
    }

    /// 離線入口：重驗已裝下載版（簽章 + 逐檔雜湊 + 目錄
    /// 精確比對）才回傳；active 損壞退上一版；皆不可用
    /// 回 nil，呼叫端退 bundled。每次呼叫全量雜湊約 15MB，
    /// 只在載入模型時呼叫，不可逐幀。
    static func verifiedInstalledModels(
        defaults: UserDefaults = .standard) -> DownloadedModels? {
        guard HotUpdater.isActivationAllowed,
              let base = try? modelsBaseDirectory() else { return nil }
        var candidates: [(version: String, hash: String?)] = []
        if let active = activeVersion(defaults: defaults) {
            candidates.append(
                (active, defaults.string(forKey: activeHashKey)))
        }
        if let previous = defaults.string(forKey: previousVersionKey),
           HotUpdater.packVersionKey(previous) != nil,
           previous != candidates.first?.version {
            candidates.append((previous, nil))
        }
        for candidate in candidates {
            let dir = base.appending(path: candidate.version,
                                     directoryHint: .isDirectory)
            if let models = verifyInstalledDirectory(
                dir, version: candidate.version,
                expectedCanonicalHash: candidate.hash) {
                return models
            }
            log.error("downloaded models \(candidate.version, privacy: .public) failed re-verification; falling back")
        }
        return nil
    }

    /// 目錄重驗：complete.json 標記綁 manifest 雜湊，
    /// manifest 驗簽 + 內容契約，逐檔 size/串流 SHA-256，
    /// 目錄檔案集合精確比對（額外/隱藏/symlink 一律拒）。
    static func verifyInstalledDirectory(
        _ dir: URL, version: String,
        expectedCanonicalHash: String? = nil) -> DownloadedModels? {
        guard let dirValues = try? dir.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true,
              dirValues.isSymbolicLink != true,
              let markerData = HotUpdater.readRegularFile(
                  at: dir.appending(path: "complete.json"),
                  cap: 64 * 1024),
              let marker = parseCompleteMarker(markerData),
              marker.version == version,
              let manifestData = HotUpdater.readRegularFile(
                  at: dir.appending(path: "manifest.json"),
                  cap: HotUpdater.maxManifestBytes),
              HotUpdater.sha256Hex(manifestData)
                  == marker.manifestSha256,
              let manifest = try? HotUpdater.parseManifest(manifestData),
              manifest.version == version,
              (try? HotUpdater.verifySignatureOnly(manifest)) != nil,
              validateModelManifest(manifest),
              HotUpdater.isSanePackVersion(manifest.version),
              HotUpdater.isAtOrAboveReplayFloor(manifest.version)
        else { return nil }
        if let expectedCanonicalHash,
           HotUpdater.isLowercaseHex64(expectedCanonicalHash),
           HotUpdater.sha256Hex(HotUpdater.canonicalData(manifest))
               != expectedCanonicalHash {
            return nil
        }
        guard directoryContentsMatch(dir: dir, manifest: manifest)
        else { return nil }
        let resolvedDir = dir.resolvingSymlinksInPath()
            .standardizedFileURL
        for file in manifest.files {
            let dest = file.path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
            guard HotUpdater.isPath(dest, inside: resolvedDir),
                  let values = try? dest.resourceValues(
                      forKeys: [.isRegularFileKey, .isSymbolicLinkKey,
                                .fileSizeKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  values.fileSize == file.size,
                  HotUpdater.streamingSHA256Hex(
                      at: dest, expectedSize: file.size) == file.sha256
            else { return nil }
        }
        func packageURL(_ path: String) -> URL {
            path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
        }
        return DownloadedModels(
            version: version,
            detectorURL: packageURL(detectorPackagePath),
            depthURL: packageURL(depthPackagePath))
    }

    private struct CompleteMarker {
        var version: String
        var manifestSha256: String
    }

    private static func parseCompleteMarker(
        _ data: Data) -> CompleteMarker? {
        guard !data.contains(0x5c),
              HotUpdater.hasNoDuplicateJSONKeys(data),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              Set(dict.keys) == ["version", "manifestSha256"],
              let version = dict["version"] as? String,
              let sha = dict["manifestSha256"] as? String,
              HotUpdater.packVersionKey(version) != nil,
              HotUpdater.isLowercaseHex64(sha)
        else { return nil }
        return CompleteMarker(version: version, manifestSha256: sha)
    }

    private static func directoryContentsMatch(
        dir: URL, manifest: HotUpdateManifest) -> Bool {
        var expectedFiles = Set(manifest.files.map(\.path))
        expectedFiles.formUnion(["manifest.json", "complete.json"])
        var expectedDirs: Set<String> = []
        for path in manifest.files.map(\.path) {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count > 1 {
                for i in 1..<parts.count {
                    expectedDirs.insert(
                        parts[0..<i].joined(separator: "/"))
                }
            }
        }
        let basePath = dir.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey,
                                         .isDirectoryKey,
                                         .isSymbolicLinkKey],
            options: []) else { return false }
        var actualFiles: Set<String> = []
        var actualDirs: Set<String> = []
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(basePath + "/") else { return false }
            let relative = String(path.dropFirst(basePath.count + 1))
            guard !relative.isEmpty,
                  !relative.split(separator: "/")
                      .contains(where: { $0.hasPrefix(".") }),
                  let values = try? url.resourceValues(
                      forKeys: [.isRegularFileKey, .isDirectoryKey,
                                .isSymbolicLinkKey]),
                  values.isSymbolicLink != true
            else { return false }
            if values.isDirectory == true {
                actualDirs.insert(relative)
            } else if values.isRegularFile == true {
                actualFiles.insert(relative)
            } else {
                return false
            }
        }
        return actualFiles == expectedFiles
            && actualDirs == expectedDirs
    }

    /// 模型 manifest 內容契約（簽章另驗）：恰 6 檔、
    /// parameters 空、size/雜湊格式/總量上限、版號與
    /// minShell 可解析。CoreML 介面契約（640/COCO/深度
    /// 形狀）由 Detector/DepthEstimator 載入 smoke 把關，
    /// 失敗保留舊模型/退 bundled，不在此重複實作。
    static func validateModelManifest(
        _ manifest: HotUpdateManifest) -> Bool {
        guard HotUpdater.packVersionKey(manifest.version) != nil,
              HotUpdater.shellVersionParts(
                  manifest.minShellVersion) != nil,
              manifest.parameters.isEmpty,
              Set(manifest.files.map(\.path)) == expectedPaths,
              manifest.files.count == expectedPaths.count
        else { return false }
        var total = 0
        for file in manifest.files {
            guard file.size > 0,
                  file.size <= HotUpdater.maxFileBytes,
                  HotUpdater.isLowercaseHex64(file.sha256)
            else { return false }
            total += file.size
            guard total <= HotUpdater.maxTotalBytes else { return false }
        }
        return true
    }

    // MARK: - 下載 / 熱更新模型

    private static let stateLock = NSLock()
    private static var inFlight = false
    private static weak var currentGuard: RedirectGuard?
    private static var lastOutcomeStorage: ModelDownloadOutcome =
        .notChecked

    static var lastOutcome: ModelDownloadOutcome {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastOutcomeStorage
    }

    private static func setOutcome(_ outcome: ModelDownloadOutcome) {
        stateLock.lock()
        lastOutcomeStorage = outcome
        stateLock.unlock()
    }

    static var isDownloadInFlight: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return inFlight
    }

    @discardableResult
    static func cancelInFlightDownload() -> Bool {
        stateLock.lock()
        let guard_ = currentGuard
        stateLock.unlock()
        guard let guard_ else { return false }
        guard_.cancelCurrent()
        return true
    }

    private static func highestSeenRecord(
        defaults: UserDefaults) -> (version: String, hash: String?)? {
        guard let raw = defaults.string(forKey: highestSeenKey)
        else { return nil }
        let parts = raw.split(separator: "|",
                              omittingEmptySubsequences: false)
        guard parts.count == 2,
              HotUpdater.packVersionKey(String(parts[0])) != nil,
              parts[1].isEmpty
                  || HotUpdater.isLowercaseHex64(String(parts[1]))
        else { return nil }
        return (String(parts[0]),
                parts[1].isEmpty ? nil : String(parts[1]))
    }

    private static func recordHighestSeen(
        version: String, canonicalHash: String,
        defaults: UserDefaults) {
        if let existing = highestSeenRecord(defaults: defaults),
           let existingKey = HotUpdater.packVersionKey(existing.version),
           let newKey = HotUpdater.packVersionKey(version),
           HotUpdater.keyCompare(newKey, existingKey) < 0 {
            return   // 單調不降
        }
        defaults.set("\(version)|\(canonicalHash)",
                     forKey: highestSeenKey)
        _ = defaults.synchronize()
    }

    /// 檢查並下載模型（首次下載與熱更新同一入口）。
    /// 任一步失敗維持現行下載版/bundled，不半套用；
    /// 結果見回傳值與 lastOutcome。偵測進行中呼叫端不應
    /// 立即 reload 模型（下載本身不碰服役中模型，安裝只
    /// 換目錄指標），停止偵測後再 reload。
    @discardableResult
    static func checkAndDownload(
        shellVersion: String,
        defaults: UserDefaults = .standard) async
        -> ModelDownloadOutcome {
        func finish(_ outcome: ModelDownloadOutcome)
            -> ModelDownloadOutcome {
            setOutcome(outcome)
            return outcome
        }
        guard HotUpdater.isActivationAllowed else {
            return finish(.disabled)
        }
        guard HotUpdater.shellVersionParts(shellVersion) != nil else {
            return finish(.invalidManifest)
        }
        guard let manifestURL = resolvedManifestURL(
            defaults: defaults) else {
            return finish(.invalidManifestURL)
        }
        stateLock.lock()
        if inFlight {
            stateLock.unlock()
            return finish(.busy)
        }
        inFlight = true
        stateLock.unlock()
        defer {
            stateLock.lock()
            inFlight = false
            currentGuard = nil
            stateLock.unlock()
        }
        let deadline = Date().addingTimeInterval(
            overallDeadlineSeconds)
        let guard_ = RedirectGuard(
            allowedHosts: allowedHosts(for: manifestURL),
            allowedPort: manifestURL.port)
        stateLock.lock()
        currentGuard = guard_
        stateLock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = overallDeadlineSeconds
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 2
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        let session = URLSession(configuration: config,
                                 delegate: guard_,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var stagingDir: URL?
        do {
            if Task.isCancelled { throw HotUpdateError.cancelled }
            var request = URLRequest(url: manifestURL)
            request.timeoutInterval = max(
                1, min(30, deadline.timeIntervalSinceNow))
            let manifestData = try await guard_.downloadData(
                request: request, cap: HotUpdater.maxManifestBytes,
                deadline: deadline, session: session)
            if Task.isCancelled { throw HotUpdateError.cancelled }
            let manifest = try HotUpdater.parseManifest(manifestData)
            // 驗簽（既有 hotupdate 公鑰）先於一切內容信任。
            do {
                try HotUpdater.verifySignatureOnly(manifest)
            } catch {
                return finish(.badSignature)
            }
            guard validateModelManifest(manifest),
                  HotUpdater.isSanePackVersion(manifest.version)
            else { return finish(.invalidManifest) }
            guard HotUpdater.version(
                shellVersion, isAtLeast: manifest.minShellVersion)
            else {
                return finish(.incompatibleShell(
                    required: manifest.minShellVersion,
                    shell: shellVersion))
            }
            guard HotUpdater.isAtOrAboveReplayFloor(manifest.version)
            else {
                return finish(.belowReplayFloor(manifest.version))
            }
            let canonicalHash = HotUpdater.sha256Hex(
                HotUpdater.canonicalData(manifest))
            // 防降版/重播：低於曾見最高或已裝版一律拒；
            // 同版異內容拒；同版同內容且本機完好 = 已最新，
            // 本機損壞則允許重下修復。
            let active = activeVersion(defaults: defaults)
            if let seen = highestSeenRecord(defaults: defaults),
               let seenKey = HotUpdater.packVersionKey(seen.version),
               let newKey = HotUpdater.packVersionKey(manifest.version) {
                let order = HotUpdater.keyCompare(newKey, seenKey)
                if order < 0 {
                    return finish(.replayBlocked(
                        version: manifest.version,
                        highestSeen: seen.version))
                }
                if order == 0, seen.hash != canonicalHash {
                    return finish(.replayBlocked(
                        version: manifest.version,
                        highestSeen: seen.version))
                }
            }
            if let active,
               let activeKey = HotUpdater.packVersionKey(active),
               let newKey = HotUpdater.packVersionKey(manifest.version),
               HotUpdater.keyCompare(newKey, activeKey) < 0 {
                return finish(.replayBlocked(
                    version: manifest.version, highestSeen: active))
            }
            if active == manifest.version,
               defaults.string(forKey: activeHashKey) == canonicalHash,
               verifiedInstalledModels(defaults: defaults)?.version
                   == manifest.version {
                recordHighestSeen(version: manifest.version,
                                  canonicalHash: canonicalHash,
                                  defaults: defaults)
                return finish(.alreadyCurrent(manifest.version))
            }
            recordHighestSeen(version: manifest.version,
                              canonicalHash: canonicalHash,
                              defaults: defaults)

            let base = try modelsBaseDirectory()
            try FileManager.default.createDirectory(
                at: base, withIntermediateDirectories: true)
            // 清崩潰殘留 staging（busy 旗標保證無並行下載）。
            if let entries = try? FileManager.default
                .contentsOfDirectory(atPath: base.path) {
                for entry in entries
                where entry.hasPrefix(".staging-") {
                    try? FileManager.default.removeItem(
                        at: base.appending(path: entry))
                }
            }
            let staging = base.appending(
                path: ".staging-\(UUID().uuidString)",
                directoryHint: .isDirectory)
            stagingDir = staging
            try FileManager.default.createDirectory(
                at: staging, withIntermediateDirectories: false)
            let resolvedStaging = staging.resolvingSymlinksInPath()
                .standardizedFileURL
            for file in manifest.files {
                guard Date() < deadline else {
                    throw HotUpdateError.deadlineExceeded
                }
                let url = manifestURL.deletingLastPathComponent()
                    .appending(path: assetName(for: file.path))
                guard url.scheme == "https",
                      let host = url.host?.lowercased(
                          with: Locale(identifier: "en_US_POSIX")),
                      allowedHosts(for: manifestURL).contains(host),
                      url.user == nil
                else { throw HotUpdateError.downloadFailed }
                let dest = file.path.split(separator: "/")
                    .reduce(staging) {
                        $0.appending(path: String($1))
                    }
                let parent = dest.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent, withIntermediateDirectories: true)
                guard HotUpdater.isPath(parent, inside: resolvedStaging)
                else { throw HotUpdateError.slotInvalid }
                let temp = parent.appending(
                    path: ".download-\(UUID().uuidString).tmp")
                var fileRequest = URLRequest(url: url)
                fileRequest.timeoutInterval = max(
                    1, min(30, deadline.timeIntervalSinceNow))
                do {
                    let result = try await guard_.downloadFile(
                        request: fileRequest, cap: file.size,
                        to: temp, deadline: deadline,
                        session: session)
                    guard result.size == file.size,
                          result.sha256Hex == file.sha256
                    else {
                        throw HotUpdateError.hashMismatch(file.path)
                    }
                    if file.path.hasSuffix("/Manifest.json") {
                        guard let data = HotUpdater.readRegularFile(
                                at: temp, cap: 64 * 1024),
                              (try? JSONSerialization.jsonObject(
                                  with: data)) != nil
                        else {
                            throw HotUpdateError.hashMismatch(
                                file.path)
                        }
                    }
                    try FileManager.default.moveItem(
                        at: temp, to: dest)
                } catch {
                    try? FileManager.default.removeItem(at: temp)
                    throw error
                }
            }
            if Task.isCancelled { throw HotUpdateError.cancelled }
            // manifest 原文 + complete 標記最後落檔，標記
            // 綁 manifest 雜湊；落檔後從磁碟全量重驗才安裝。
            try manifestData.write(
                to: staging.appending(path: "manifest.json"),
                options: .atomic)
            let markerText = "{\"manifestSha256\":\""
                + HotUpdater.sha256Hex(manifestData)
                + "\",\"version\":"
                + HotUpdater.jsonString(manifest.version) + "}"
            try Data(markerText.utf8).write(
                to: staging.appending(path: "complete.json"),
                options: .atomic)
            guard verifyInstalledDirectory(
                    staging, version: manifest.version,
                    expectedCanonicalHash: canonicalHash) != nil
            else { return finish(.verificationFailed) }

            // 安裝：rename 進版號目錄（同卷原子）。既有同版
            // 目錄完好則保留它、丟 staging；損壞則先移開，
            // 新版就位後刪除移開者。
            let dest = base.appending(path: manifest.version,
                                      directoryHint: .isDirectory)
            var aside: URL?
            if FileManager.default.fileExists(atPath: dest.path) {
                if verifyInstalledDirectory(
                    dest, version: manifest.version,
                    expectedCanonicalHash: canonicalHash) != nil {
                    try? FileManager.default.removeItem(at: staging)
                    stagingDir = nil
                } else {
                    let asideURL = base.appending(
                        path: ".corrupt-\(UUID().uuidString)",
                        directoryHint: .isDirectory)
                    try FileManager.default.moveItem(
                        at: dest, to: asideURL)
                    aside = asideURL
                    try FileManager.default.moveItem(
                        at: staging, to: dest)
                    stagingDir = nil
                }
            } else {
                try FileManager.default.moveItem(
                    at: staging, to: dest)
                stagingDir = nil
            }
            if let aside {
                try? FileManager.default.removeItem(at: aside)
            }
            // 指標切換：上一版保留作備援，其餘舊版修剪。
            if let active, active != manifest.version {
                defaults.set(active, forKey: previousVersionKey)
            }
            defaults.set(manifest.version, forKey: activeVersionKey)
            defaults.set(canonicalHash, forKey: activeHashKey)
            _ = defaults.synchronize()
            pruneOldVersions(base: base, defaults: defaults)
            log.info("models \(manifest.version, privacy: .public) downloaded and installed")
            return finish(.installed(manifest.version))
        } catch let error as HotUpdateError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            switch error {
            case .cancelled:
                return finish(.cancelled)
            case .deadlineExceeded:
                return finish(.deadlineExceeded)
            case .hashMismatch, .slotInvalid:
                return finish(.verificationFailed)
            case .invalidManifest:
                return finish(.invalidManifest)
            case .badSignature:
                return finish(.badSignature)
            default:
                return finish(.downloadFailed)
            }
        } catch is CancellationError {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            return finish(.cancelled)
        } catch {
            if let stagingDir {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            return finish(.downloadFailed)
        }
    }

    private static func pruneOldVersions(
        base: URL, defaults: UserDefaults) {
        let keep: Set<String> = [
            defaults.string(forKey: activeVersionKey),
            defaults.string(forKey: previousVersionKey),
        ].compactMap { $0 }.reduce(into: Set<String>()) {
            $0.insert($1)
        }
        guard let entries = try? FileManager.default
            .contentsOfDirectory(atPath: base.path) else { return }
        for entry in entries
        where HotUpdater.packVersionKey(entry) != nil
            && !keep.contains(entry) {
            try? FileManager.default.removeItem(
                at: base.appending(path: entry))
        }
    }
}
