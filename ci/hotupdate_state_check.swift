import Foundation

// CI harness（macOS job，P0-8）：與 Sources/HotUpdate.swift +
// ci/webdiagnostics_stub.swift 一起以釘版 Xcode swiftc 編譯後
// 執行，實跑熱更新狀態機契約：installGate / writeState /
// confirmHealthy / beginLaunchTrialCheck / rollback。
// 以前這些只有靜態字串檢查，狀態機回歸（重播放行、降級寫入、
// 首幀 ack 直接晉升、試啟動耗盡不回退、transient 被永久封殺）
// 要到真機才爆。
//
// Fixture：hotupdate-dist/ 真包（已簽 manifest + 三檔），版號/
// minShell/canonical 雜湊一律執行期從 manifest 動態讀取，
// bundled 版號從 WebUI/version.json 標記動態讀取——本檔不寫死
// 任何包版號（static_checks 斷言），dist 換版不需改 harness。
// 槽佈局比照 commit 落槽形狀組裝（manifest 原文 +
// parameters.json + slot-complete.json 標記綁定兩者雜湊），
// confirmHealthy 走 verifiedSlotManifest 全量重驗（簽章/逐檔
// 雜湊/出處），不是 mock。
//
// 隔離：每案例用獨立 UserDefaults suite（UUID suiteName，
// 結束 removePersistentDomain），絕不碰標準 defaults 域的
// 狀態鍵（HotUpdate 內部診斷摘要寫標準域，屬 CLI 程序自身
// 域、workflow 以 HOME 指到 RUNNER_TEMP 下隔離）。
// 槽目錄：以 HotUpdater.baseDirectoryOverride 指向
// temp 目錄（子程序 phase 以 --base 傳同一 temp 根，
// 槽內容跨程序共享比照真實重啟），不碰真實
// Application Support；workflow 另以 HOME=<temp> 執行，
// defaults suite 與診斷摘要亦全落在 temp。
//
// 程序全域狀態（trialCheckDoneThisProcess 一次性、
// suppressedVersions 本次抑制）無法在同程序重置，故
// beginLaunchTrialCheck 計數/noPending 一次性、以及
// transient/耗盡冷卻結束後的同版重裝放行，以子程序
// （--phase，重新 exec 自身）驗證——那正是真實重啟語意。

private var failures = 0
private var checks = 0

private func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition {
        print("ok \(checks) - \(name)")
    } else {
        failures += 1
        FileHandle.standardError.write(Data(
            "FAIL \(checks) - \(name)\n".utf8))
    }
}

private func fatal(_ message: String) -> Never {
    FileHandle.standardError.write(Data(
        ("::error::hotupdate_state_check: \(message)\n").utf8))
    exit(1)
}

private struct Fixture {
    var distDir: URL
    var manifestData: Data
    var manifest: HotUpdateManifest
    var version: String { manifest.version }
    var shell: String { manifest.minShellVersion }
    var bundled: String
    var canonicalHash: String
    var nextVersion: String
    var otherHash: String
}

private func loadFixture(distPath: String,
                         markerPath: String) -> Fixture {
    let distDir = URL(fileURLWithPath: distPath,
                      isDirectory: true)
    let manifestURL = distDir.appending(path: "manifest.json")
    guard let manifestData = try? Data(contentsOf: manifestURL)
    else {
        fatal("cannot read \(manifestURL.path) "
              + "(dist fixture missing; run from repo root)")
    }
    let manifest: HotUpdateManifest
    do {
        manifest = try HotUpdater.parseManifest(manifestData)
    } catch {
        fatal("dist manifest.json does not parse: \(error)")
    }
    guard let markerData = try? Data(
            contentsOf: URL(fileURLWithPath: markerPath)),
          let object = try? JSONSerialization.jsonObject(
              with: markerData),
          let dict = object as? [String: Any],
          let bundled = dict["version"] as? String
    else {
        fatal("cannot read bundled marker \(markerPath)")
    }
    guard let key = HotUpdater.packVersionKey(manifest.version),
          key.count == 4 else {
        fatal("dist version \(manifest.version) unparseable")
    }
    let next = String(format: "%04d.%02d.%02d-%d",
                      key[0], key[1], key[2], key[3] + 1)
    let hash = HotUpdater.sha256Hex(
        HotUpdater.canonicalData(manifest))
    var other = String(repeating: "0", count: 64)
    if other == hash { other = String(repeating: "1", count: 64) }
    return Fixture(distDir: distDir,
                   manifestData: manifestData,
                   manifest: manifest,
                   bundled: bundled,
                   canonicalHash: hash,
                   nextVersion: next,
                   otherHash: other)
}

// MARK: - 隔離 defaults

private var suiteNames: [String] = []

private func freshDefaults() -> UserDefaults {
    let name = "ci.hotupdate-state-check."
        + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: name) else {
        fatal("cannot create isolated defaults suite \(name)")
    }
    suiteNames.append(name)
    return defaults
}

private func namedDefaults(_ name: String) -> UserDefaults {
    guard let defaults = UserDefaults(suiteName: name) else {
        fatal("cannot open defaults suite \(name)")
    }
    return defaults
}

private func cleanupSuites() {
    for name in suiteNames {
        UserDefaults(suiteName: name)?
            .removePersistentDomain(forName: name)
    }
    suiteNames = []
}

private func setPending(_ defaults: UserDefaults, slot: String,
                        version: String, attempts: Int,
                        firstEpoch: TimeInterval) {
    defaults.set("\(slot)|\(version)|\(attempts)"
                 + "|\(Int(firstEpoch))",
                 forKey: HotUpdater.pendingTrialKey)
    _ = defaults.synchronize()
}

private func setRawPending(_ defaults: UserDefaults,
                           _ raw: String) {
    defaults.set(raw, forKey: HotUpdater.pendingTrialKey)
    _ = defaults.synchronize()
}

private func setRawState(_ defaults: UserDefaults, slot: String,
                         version: String) {
    // 模擬狀態被拼湊/備份還原：繞過 writeState 降級防護
    // 直接寫鍵，驗消費端（confirm/rollback）不認拼湊狀態。
    defaults.set("\(slot)|\(version)",
                 forKey: HotUpdater.activeStateKey)
    _ = defaults.synchronize()
}

// MARK: - 槽 fixture

private var preparedBase: URL?

/// temp baseDirectoryOverride：主程序建唯一 temp 根並設定
/// override；子程序 phase 以 --base 收到同一根（槽共享）。
private func prepareBase() -> URL {
    let base = FileManager.default.temporaryDirectory
        .appending(path: "hotupdate-state-check-"
                   + UUID().uuidString,
                   directoryHint: .isDirectory)
    do {
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true)
    } catch {
        fatal("cannot create temp base \(base.path): \(error)")
    }
    HotUpdater.baseDirectoryOverride = base
    preparedBase = base
    print("hotupdate_state_check base=\(base.path)")
    return base
}

private func adoptBase(_ path: String) {
    let base = URL(fileURLWithPath: path, isDirectory: true)
    guard FileManager.default.fileExists(atPath: base.path)
    else {
        fatal("--base \(path) does not exist "
              + "(parent temp base missing)")
    }
    HotUpdater.baseDirectoryOverride = base
}

private func cleanupBase() {
    HotUpdater.baseDirectoryOverride = nil
    guard let base = preparedBase else { return }
    try? FileManager.default.removeItem(at: base)
    preparedBase = nil
}

/// 比照 commit 落槽形狀把 dist 真包裝進槽：manifest 檔案
/// 原文複製 + parameters.json（canonical 參數）+
/// slot-complete.json 標記（綁定 manifest/parameters 雜湊）。
private func installSlot(_ slot: String, _ fx: Fixture) {
    let fm = FileManager.default
    let dir: URL
    do {
        dir = try HotUpdater.slotDirectory(slot)
        try fm.createDirectory(at: dir,
                               withIntermediateDirectories: true)
        for file in fx.manifest.files {
            let src = file.path.split(separator: "/")
                .reduce(fx.distDir) {
                    $0.appending(path: String($1))
                }
            let dest = file.path.split(separator: "/")
                .reduce(dir) { $0.appending(path: String($1)) }
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try fm.copyItem(at: src, to: dest)
        }
        let params = HotUpdater.canonicalParametersData(
            fx.manifest.parameters)
        try fx.manifestData.write(
            to: dir.appending(path: "manifest.json"),
            options: .atomic)
        try params.write(
            to: dir.appending(path: "parameters.json"),
            options: .atomic)
        let marker = "{\"manifestSha256\":\""
            + HotUpdater.sha256Hex(fx.manifestData)
            + "\",\"minShellVersion\":"
            + HotUpdater.jsonString(fx.shell)
            + ",\"parametersSha256\":\""
            + HotUpdater.sha256Hex(params)
            + "\",\"version\":"
            + HotUpdater.jsonString(fx.version) + "}"
        try Data(marker.utf8).write(
            to: dir.appending(path: "slot-complete.json"),
            options: .atomic)
    } catch {
        fatal("installSlot \(slot) failed: \(error)")
    }
}

// MARK: - 子程序 phase

private func runPhase(_ phase: String, extra: [String],
                      distPath: String, markerPath: String) {
    var exe = CommandLine.arguments[0]
    if !exe.hasPrefix("/") {
        exe = FileManager.default.currentDirectoryPath
            + "/" + exe
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: exe)
    guard let base = preparedBase else {
        check(false, "spawn phase \(phase): base not prepared")
        return
    }
    process.arguments = [distPath, markerPath,
                         "--base", base.path,
                         "--phase", phase] + extra
    do {
        try process.run()
    } catch {
        check(false, "spawn phase \(phase): \(error)")
        return
    }
    process.waitUntilExit()
    check(process.terminationStatus == 0,
          "phase \(phase) exit 0 "
          + "(got \(process.terminationStatus))")
}

private func phaseTrial(_ fx: Fixture) {
    // 試啟動計數：attempts 1 -> 本次 attempt 2，pending 更新。
    let d = freshDefaults()
    setRawState(d, slot: "slotB", version: fx.version)
    setPending(d, slot: "slotB", version: fx.version,
               attempts: 1,
               firstEpoch: Date().timeIntervalSince1970)
    let outcome = HotUpdater.beginLaunchTrialCheck(
        shellVersion: fx.shell, bundledVersion: fx.bundled,
        defaults: d)
    check(outcome == .trial(version: fx.version, attempt: 2),
          "beginLaunchTrialCheck counts trial attempt 2")
    check(HotUpdater.pendingTrial(defaults: d)?.attempts == 2,
          "pendingTrial attempts persisted as 2")
    check(HotUpdater.readState(defaults: d).version
          == fx.version,
          "trial keeps active version")
}

private func phaseNoPending(_ fx: Fixture) {
    // 無 pending -> noPending；同程序第二次呼叫即使已出現
    // pending 也不再計數（trialCheckDoneThisProcess 一次性，
    // resolve/activeParameters 重複呼叫不得燒試啟動次數）。
    let d = freshDefaults()
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell,
            bundledVersion: fx.bundled, defaults: d)
          == .noPending,
          "beginLaunchTrialCheck noPending on fresh state")
    setRawState(d, slot: "slotB", version: fx.version)
    setPending(d, slot: "slotB", version: fx.version,
               attempts: 1,
               firstEpoch: Date().timeIntervalSince1970)
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell,
            bundledVersion: fx.bundled, defaults: d)
          == .noPending,
          "beginLaunchTrialCheck one-shot per process")
    check(HotUpdater.pendingTrial(defaults: d)?.attempts == 1,
          "one-shot second call does not burn trial attempt")
}

private func phaseShellTrial(_ fx: Fixture, suite: String) {
    // G4 殼試用：舊 state 無 confirmedShell（主程序種
    // LKG active、無 pending）視同殼變更，首啟合成
    // pendingTrial 計數 attempt 1；首 ack 只暫定、不記錄
    // 新殼；attempt>=2 持續確認晉升才記錄 confirmedShell。
    let d = namedDefaults(suite)
    check(HotUpdater.confirmedShell(defaults: d) == nil,
          "shell trial fixture starts without confirmedShell")
    let outcome = HotUpdater.beginLaunchTrialCheck(
        shellVersion: fx.shell, shellBuild: "2",
        bundledVersion: fx.bundled, defaults: d)
    check(outcome == .trial(version: fx.version, attempt: 1),
          "shell change synthesizes trial attempt 1")
    check(HotUpdater.pendingTrial(defaults: d)?.attempts == 1,
          "shell trial pending persisted attempts 1")
    check(HotUpdater.confirmHealthy(
            version: fx.version, shellVersion: fx.shell,
            shellBuild: "2", bundledVersion: fx.bundled,
            defaults: d),
          "shell trial first ack accepted")
    check(HotUpdater.provisionalConfirm(defaults: d)?.version
          == fx.version
          && HotUpdater.confirmedShell(defaults: d) == nil
          && HotUpdater.pendingTrial(defaults: d) != nil,
          "shell trial first ack provisional only, "
          + "new shell not recorded yet")
    setPending(d, slot: "slotB", version: fx.version,
               attempts: 2,
               firstEpoch: Date().timeIntervalSince1970)
    check(HotUpdater.confirmHealthy(
            version: fx.version, shellVersion: fx.shell,
            shellBuild: "2", bundledVersion: fx.bundled,
            defaults: d),
          "shell trial sustained confirm accepted")
    check(HotUpdater.confirmedShell(defaults: d)
          == .init(slot: "slotB", version: fx.version,
                   shellVersion: fx.shell, shellBuild: "2"),
          "promotion records confirmedShell version+build")
    check(HotUpdater.pendingTrial(defaults: d) == nil
          && HotUpdater.lastKnownGood(defaults: d)
            == .init(slot: "slotB", version: fx.version),
          "shell trial promotion clears pending, keeps LKG")
}

private func phaseShellConfirmed(_ fx: Fixture, suite: String) {
    // 同殼（版號+build 皆同）重啟不再合成試用。
    let d = namedDefaults(suite)
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "2",
            bundledVersion: fx.bundled, defaults: d)
          == .noPending,
          "confirmed shell relaunch does not re-trial")
    check(HotUpdater.pendingTrial(defaults: d) == nil
          && HotUpdater.readState(defaults: d).version
            == fx.version,
          "confirmed shell keeps active pack, no pending")
}

private func phaseShellChange(_ fx: Fixture, suite: String) {
    // build 變更（同版號）亦視同殼變更重新試用。
    let d = namedDefaults(suite)
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "3",
            bundledVersion: fx.bundled, defaults: d)
          == .trial(version: fx.version, attempt: 1),
          "shell build change re-trials active pack")
    check(HotUpdater.pendingTrial(defaults: d)?.attempts == 1
          && HotUpdater.confirmedShell(defaults: d)?.shellBuild
            == "2",
          "build-change trial pending, old confirmedShell kept")
}

private func phaseShellExhaust(_ fx: Fixture, suite: String) {
    // 殼試用耗盡（主程序已把 attempts 設至上限）：自動
    // 回退 bundled、撤銷耗盡版 LKG 證明、記耗盡不記失敗。
    let d = namedDefaults(suite)
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "3",
            bundledVersion: fx.bundled, defaults: d)
          == .autoRolledBack(from: fx.version, to: "bundled"),
          "shell trial exhaustion auto-rolls back to bundled")
    check(HotUpdater.readState(defaults: d).version == "bundled"
          && HotUpdater.pendingTrial(defaults: d) == nil,
          "shell exhaustion clears pending, state bundled")
    check(HotUpdater.lastKnownGood(defaults: d) == nil,
          "shell exhaustion invalidates LKG proof")
    check(HotUpdater.trialExhaustionCount(
            fx.version, defaults: d) == 1
          && !HotUpdater.isFailedVersion(
                fx.version, defaults: d),
          "shell exhaustion recorded, not packFault")
}

private func phaseCorruptPending(_ fx: Fixture, suite: String) {
    // corrupt pending（attempts 非數字）：清記錄、退
    // bundled、最高已裝證據保留、quarantine 解除。
    let d = namedDefaults(suite)
    check(HotUpdater.pendingTrial(defaults: d) == nil
          && HotUpdater.corruptStateKeys(defaults: d)
            .contains(HotUpdater.pendingTrialKey),
          "corrupt pending fixture is quarantined pre-check")
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "2",
            bundledVersion: fx.bundled, defaults: d)
          == .autoRolledBack(from: fx.version, to: "bundled"),
          "corrupt pending clears and retreats to bundled")
    check(d.object(forKey: HotUpdater.pendingTrialKey) == nil
          && HotUpdater.readState(defaults: d).version
            == "bundled",
          "corrupt pending record removed, state bundled")
    check(HotUpdater.corruptStateKeys(defaults: d).isEmpty,
          "corrupt pending quarantine lifted after clear")
    check(HotUpdater.highestInstalledRecord(defaults: d)?
            .version == fx.version,
          "corrupt pending evidence kept in highestInstalled")
    check(!HotUpdater.isFailedVersion(fx.version, defaults: d),
          "corrupt pending is not packFault")
}

private func phaseHugePending(_ fx: Fixture) {
    // 竄改 attempts=Int.max + firstEpoch 巨大：解析 clamp、
    // begin 耗盡回退，不 overflow/Int() trap。
    let d = freshDefaults()
    setRawState(d, slot: "slotB", version: fx.version)
    setRawPending(d, "slotB|\(fx.version)|\(Int.max)|1e30")
    let parsed = HotUpdater.pendingTrial(defaults: d)
    check(parsed?.attempts
          == HotUpdater.pendingTrialAttemptsCap,
          "huge attempts clamped at parse")
    check(parsed?.firstEpoch
          == HotUpdater.pendingTrialFirstEpochCap,
          "huge firstEpoch clamped at parse")
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "2",
            bundledVersion: fx.bundled, defaults: d)
          == .autoRolledBack(from: fx.version, to: "bundled"),
          "huge attempts exhausts without overflow trap")
}

private func phaseEpochPending(_ fx: Fixture) {
    // firstEpoch 非有限只丟棄 epoch，記錄本體照常計數。
    let d = freshDefaults()
    setRawState(d, slot: "slotB", version: fx.version)
    setRawPending(d, "slotB|\(fx.version)|1|inf")
    let parsed = HotUpdater.pendingTrial(defaults: d)
    check(parsed?.attempts == 1 && parsed?.firstEpoch == 0,
          "non-finite firstEpoch discarded, record kept")
    check(HotUpdater.corruptStateKeys(defaults: d).isEmpty,
          "non-finite firstEpoch is not corrupt quarantine")
    check(HotUpdater.beginLaunchTrialCheck(
            shellVersion: fx.shell, shellBuild: "2",
            bundledVersion: fx.bundled, defaults: d)
          == .trial(version: fx.version, attempt: 2),
          "epoch-discarded pending still counts trial")
    let persisted = HotUpdater.pendingTrial(defaults: d)
    check(persisted?.attempts == 2
          && (persisted?.firstEpoch ?? 0) > 0
          && (persisted?.firstEpoch ?? .infinity)
            <= HotUpdater.pendingTrialFirstEpochCap,
          "trial rewrite persists sane firstEpoch")
}

private func phaseReinstall(_ fx: Fixture,
                            transientSuite: String,
                            exhaustedSuite: String) {
    // 重啟後（新程序、無本次抑制）：transient rollback 與
    // 第一次耗盡冷卻結束的同版同內容重裝放行；同版異內容
    // 仍擋。suite 由主程序建立並傳入，本 phase 不清。
    for (label, suite) in [("transient", transientSuite),
                           ("trial-exhausted", exhaustedSuite)] {
        let d = namedDefaults(suite)
        check(HotUpdater.installGate(
                version: fx.version,
                canonicalHash: fx.canonicalHash, defaults: d)
              == .allowed,
              "\(label): same-version same-content reinstall "
              + "allowed after restart")
        check(HotUpdater.installGate(
                version: fx.version,
                canonicalHash: fx.otherHash, defaults: d)
              == .replayBlocked(highest: fx.version),
              "\(label): same-version different-content "
              + "reinstall still replayBlocked")
    }
}

// MARK: - 主流程

@main
struct HotUpdateStateCheck {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let distPath = args.first ?? "hotupdate-dist"
        let markerPath = args.count > 1
            ? args[1] : "WebUI/version.json"
        let fx = loadFixture(distPath: distPath,
                             markerPath: markerPath)
        print("hotupdate_state_check dist=\(fx.version) "
              + "bundled=\(fx.bundled) shell>=\(fx.shell)")

        if let idx = args.firstIndex(of: "--base"),
           idx + 1 < args.count {
            adoptBase(args[idx + 1])
        }
        if let idx = args.firstIndex(of: "--phase") {
            guard idx + 1 < args.count else {
                fatal("--phase without name")
            }
            switch args[idx + 1] {
            case "trial":
                phaseTrial(fx)
            case "nopending":
                phaseNoPending(fx)
            case "shelltrial", "shellconfirmed",
                 "shellchange", "shellexhaust",
                 "corruptpending":
                guard idx + 2 < args.count else {
                    fatal("--phase \(args[idx + 1]) needs a suite")
                }
                let suite = args[idx + 2]
                switch args[idx + 1] {
                case "shelltrial":
                    phaseShellTrial(fx, suite: suite)
                case "shellconfirmed":
                    phaseShellConfirmed(fx, suite: suite)
                case "shellchange":
                    phaseShellChange(fx, suite: suite)
                case "shellexhaust":
                    phaseShellExhaust(fx, suite: suite)
                default:
                    phaseCorruptPending(fx, suite: suite)
                }
            case "hugepending":
                phaseHugePending(fx)
            case "epochpending":
                phaseEpochPending(fx)
            case "reinstall":
                guard idx + 3 < args.count else {
                    fatal("--phase reinstall needs two suites")
                }
                phaseReinstall(fx,
                               transientSuite: args[idx + 2],
                               exhaustedSuite: args[idx + 3])
            default:
                fatal("unknown phase \(args[idx + 1])")
            }
            cleanupSuites()
            print(failures == 0
                  ? "hotupdate_state_check phase OK "
                    + "(\(checks) checks)"
                  : "hotupdate_state_check phase FAILED "
                    + "(\(failures)/\(checks))")
            exit(failures == 0 ? 0 : 1)
        }

        runMain(fx, distPath: distPath, markerPath: markerPath)
        cleanupSuites()
        cleanupBase()
        print(failures == 0
              ? "Swift hotupdate state machine OK "
                + "(\(checks) checks, dist \(fx.version))"
              : "Swift hotupdate state machine FAILED "
                + "(\(failures)/\(checks) checks)")
        exit(failures == 0 ? 0 : 1)
    }

    static func runMain(_ fx: Fixture, distPath: String,
                        markerPath: String) {
        let now = Date().timeIntervalSince1970
        let v = fx.version
        let hash = fx.canonicalHash
        let other = fx.otherHash
        let next = fx.nextVersion

        // Fixture 前提：dist 真包必須可啟用、比 bundled 新、
        // 達重播下限，否則後續案例全是假紅/假綠。
        check(HotUpdater.isActivationAllowed,
              "isActivationAllowed (trust anchor + canonical)")
        check(HotUpdater.isSanePackVersion(v),
              "dist version sane")
        check(HotUpdater.isAtOrAboveReplayFloor(v),
              "dist version at/above replay floor")
        check(HotUpdater.isStrictlyNewerVersion(
                v, than: fx.bundled),
              "dist version newer than bundled marker")

        // --- rejectedParameterKeys 行為案（參數整組驗證
        // 單一入口此前無行為測試，只有 needle 契約）---
        do {
            func rejected(
                _ params: [String: Double]) -> [String] {
                HotUpdater.rejectedParameterKeys(from: params)
            }
            check(rejected([:]).isEmpty,
                  "rejectedParameterKeys empty dict passes")
            check(rejected(["bogusKey": 1]).contains("bogusKey"),
                  "rejectedParameterKeys unknown key rejected")
            check(rejected(["vehicleNightThreshold": .nan])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys NaN rejected")
            check(rejected(["vehicleNightThreshold": .infinity])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys +Inf rejected")
            check(rejected(
                    ["vehicleNightThreshold": -.infinity])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys -Inf rejected")
            // bounds 邊界 ±ε（4 位小數內）
            check(rejected(["vehicleNightThreshold": 0.45])
                    .isEmpty,
                  "rejectedParameterKeys lower bound passes")
            check(rejected(["vehicleNightThreshold": 0.4499])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys below bound rejected")
            check(rejected(["vehicleNightThreshold": 0.70])
                    .isEmpty,
                  "rejectedParameterKeys upper bound passes")
            check(rejected(["vehicleNightThreshold": 0.7001])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys above bound rejected")
            // 幀數非整數
            check(rejected(["predictMissFrames": 5.5])
                    .contains("predictMissFrames"),
                  "rejectedParameterKeys fractional frames "
                  + "rejected")
            check(rejected(["predictMissFrames": 5]).isEmpty,
                  "rejectedParameterKeys integer frames passes")
            // 5 位小數（canonical 上限 4 位）
            check(rejected(["vehicleNightThreshold": 0.55001])
                    .contains("vehicleNightThreshold"),
                  "rejectedParameterKeys 5 decimals rejected")
            check(rejected(["vehicleNightThreshold": 0.5501])
                    .isEmpty,
                  "rejectedParameterKeys 4 decimals passes")
            // TTC gap/ratio 邊界：gap 恰 0.8 且 ratio 恰
            // 1.4 過；gap 差 ε 或 ratio 不足拒，兩鍵皆
            // supplied 時兩鍵皆標。
            check(rejected(["dangerTtcSeconds": 2.0,
                            "cautionTtcSeconds": 2.8]).isEmpty,
                  "rejectedParameterKeys TTC gap/ratio exact "
                  + "boundary passes")
            check(rejected(["dangerTtcSeconds": 2.0,
                            "cautionTtcSeconds": 2.7999])
                    == ["cautionTtcSeconds", "dangerTtcSeconds"],
                  "rejectedParameterKeys TTC gap epsilon "
                  + "below marks both supplied")
            check(rejected(["dangerTtcSeconds": 2.2,
                            "cautionTtcSeconds": 3.0])
                    == ["cautionTtcSeconds", "dangerTtcSeconds"],
                  "rejectedParameterKeys TTC ratio below "
                  + "marks both supplied")
            // 跨參數 supplied/absent：只給一鍵違規只標
            // 該鍵（另一鍵用預設有效值判定）。
            check(rejected(["dangerTtcSeconds": 2.2])
                    == ["dangerTtcSeconds"],
                  "rejectedParameterKeys TTC supplied-only "
                  + "marks supplied key")
            check(rejected(["cautionTtcSeconds": 2.4])
                    == ["cautionTtcSeconds"],
                  "rejectedParameterKeys TTC caution-only "
                  + "marks supplied key")
            // road gap 邊界：exit-enter 恰 0.5 過、差 ε 拒
            check(rejected(["roadEnterM": 10.0,
                            "roadExitM": 10.5]).isEmpty,
                  "rejectedParameterKeys road gap exact "
                  + "boundary passes")
            check(rejected(["roadEnterM": 10.0,
                            "roadExitM": 10.4999])
                    == ["roadEnterM", "roadExitM"],
                  "rejectedParameterKeys road gap epsilon "
                  + "below marks both supplied")
            check(rejected(["roadExitM": 9.9]) == ["roadExitM"],
                  "rejectedParameterKeys road supplied-only "
                  + "marks supplied key")
            // count 超限：12 已知鍵 + 1 未知 = 13 > bounds
            var many: [String: Double] = ["bogusKey": 1]
            for (key, value) in HotUpdater.parameterDefaults {
                many[key] = value
            }
            check(rejected(many).contains("count"),
                  "rejectedParameterKeys count over limit "
                  + "rejected")
        }

        _ = prepareBase()

        // --- installGate（尚無槽證據）---
        do {
            let d = freshDefaults()
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d) == .allowed,
                  "installGate fresh allows dist version")
            check(HotUpdater.installGate(
                    version: next, canonicalHash: other,
                    defaults: d) == .allowed,
                  "installGate fresh allows newer version")
            check(HotUpdater.installGate(
                    version: "not-a-version",
                    canonicalHash: hash, defaults: d)
                  == .replayBlocked(highest: "unknown"),
                  "installGate unparseable version blocked")
        }
        do {
            let d = freshDefaults()
            HotUpdater.recordHighestSeen(
                version: v, canonicalHash: hash, defaults: d)
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d) == .allowed,
                  "installGate same seen version+content "
                  + "retry allowed")
            check(HotUpdater.installGate(
                    version: v, canonicalHash: other,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "installGate same version different content "
                  + "blocked")
            check(HotUpdater.installGate(
                    version: fx.bundled, canonicalHash: other,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "installGate older than highest seen blocked")
            check(HotUpdater.installGate(
                    version: next, canonicalHash: other,
                    defaults: d) == .allowed,
                  "installGate newer than highest seen allowed")
        }
        do {
            let d = freshDefaults()
            HotUpdater.writeState(
                .init(slot: "slotB", version: v), defaults: d)
            HotUpdater.recordHighestInstalled(
                version: v, canonicalHash: hash, defaults: d)
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d) == .notNewer,
                  "installGate active same version+content "
                  + "is notNewer")
            check(HotUpdater.installGate(
                    version: v, canonicalHash: other,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "installGate active same version different "
                  + "content blocked, not notNewer")
        }
        do {
            let d = freshDefaults()
            d.set("garbage", forKey: HotUpdater.highestSeenKey)
            _ = d.synchronize()
            check(HotUpdater.installGate(
                    version: next, canonicalHash: other,
                    defaults: d)
                  == .replayBlocked(highest: "unknown"),
                  "installGate corrupt high-water record "
                  + "fail-closed")
        }

        // --- writeState / readState ---
        do {
            let d = freshDefaults()
            check(HotUpdater.readState(defaults: d)
                  == .init(slot: "slotA", version: "bundled"),
                  "readState fresh is slotA/bundled")
            HotUpdater.writeState(
                .init(slot: "slotB", version: v), defaults: d)
            check(HotUpdater.readState(defaults: d)
                  == .init(slot: "slotB", version: v),
                  "writeState/readState round-trip")
            check(d.string(forKey: HotUpdater.legacySlotKey)
                  == "slotB"
                  && d.string(forKey: HotUpdater.legacyVersionKey)
                  == v,
                  "writeState mirrors legacy keys")
            HotUpdater.recordHighestInstalled(
                version: next, canonicalHash: other,
                defaults: d)
            HotUpdater.writeState(
                .init(slot: "slotA", version: v), defaults: d)
            check(HotUpdater.readState(defaults: d)
                  == .init(slot: "slotB", version: v),
                  "writeState downgrade below evidence floor "
                  + "refused")
            setPending(d, slot: "slotA", version: v,
                       attempts: 0, firstEpoch: now)
            HotUpdater.writeState(
                .init(slot: "slotA", version: v), defaults: d)
            check(HotUpdater.readState(defaults: d)
                  == .init(slot: "slotA", version: v),
                  "writeState pendingTrial exact match allowed "
                  + "below floor")
            HotUpdater.writeState(
                .init(slot: "slotA", version: "bundled"),
                defaults: d)
            check(HotUpdater.readState(defaults: d).version
                  == "bundled",
                  "writeState bundled always allowed")
        }
        do {
            let d = freshDefaults()
            d.set("slotC|\(v)",
                  forKey: HotUpdater.activeStateKey)
            _ = d.synchronize()
            check(HotUpdater.readState(defaults: d)
                  == .init(slot: "slotA", version: "bundled"),
                  "readState corrupt activeState fail-closed "
                  + "to bundled")
            let d2 = freshDefaults()
            d2.set(v, forKey: HotUpdater.legacyVersionKey)
            _ = d2.synchronize()
            check(HotUpdater.readState(defaults: d2)
                  == .init(slot: "slotA", version: "bundled"),
                  "readState legacy version without slot "
                  + "not assembled into active")
        }

        // --- 裝槽：槽證據 + 全量重驗 ---
        installSlot("slotB", fx)
        do {
            let d = freshDefaults()
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "installGate signed slot evidence blocks "
                  + "same-version reinstall on fresh defaults")
            check(HotUpdater.installGate(
                    version: next, canonicalHash: other,
                    defaults: d) == .allowed,
                  "installGate newer than slot evidence allowed")
            setPending(d, slot: "slotB", version: v,
                       attempts: 1, firstEpoch: now)
            setRawState(d, slot: "slotB", version: v)
            check(HotUpdater.verifiedSlotManifest(
                    slot: "slotB", shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d)?
                    .version == v,
                  "verifiedSlotManifest accepts dist fixture "
                  + "slot (signature+hashes+provenance)")
        }
        do {
            // 竄改槽內容必須重驗失敗（逐檔雜湊），不得採用。
            installSlot("slotA", fx)
            let dir: URL
            do {
                dir = try HotUpdater.slotDirectory("slotA")
                let first = fx.manifest.files[0].path
                let target = first.split(separator: "/")
                    .reduce(dir) {
                        $0.appending(path: String($1))
                    }
                var data = try Data(contentsOf: target)
                data.append(0x21)
                try data.write(to: target)
            } catch {
                fatal("tamper fixture setup failed: \(error)")
            }
            let d = freshDefaults()
            check(HotUpdater.verifiedManifest(
                    in: dir, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d)
                  == nil,
                  "verifiedManifest rejects tampered slot file")
            try? FileManager.default.removeItem(at: dir)
        }

        // --- confirmHealthy 兩階段晉升 ---
        do {
            let d = freshDefaults()
            setRawState(d, slot: "slotB", version: v)
            setPending(d, slot: "slotB", version: v,
                       attempts: 1, firstEpoch: now)
            HotUpdater.recordHighestInstalled(
                version: v, canonicalHash: hash, defaults: d)
            check(HotUpdater.confirmHealthy(
                    version: v, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy first ack accepted")
            check(HotUpdater.provisionalConfirm(defaults: d)?
                    .version == v,
                  "first ack records provisionalConfirm only")
            check(HotUpdater.lastKnownGood(defaults: d) == nil
                  && HotUpdater.pendingTrial(defaults: d)
                    != nil,
                  "first ack does not promote LKG or clear "
                  + "pending (rollback preserved)")
            check(HotUpdater.confirmHealthy(
                    version: v, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy immediate re-ack accepted")
            check(HotUpdater.lastKnownGood(defaults: d) == nil,
                  "immediate re-ack still not sustained, "
                  + "no promotion")
            setPending(d, slot: "slotB", version: v,
                       attempts: 2, firstEpoch: now)
            check(HotUpdater.confirmHealthy(
                    version: v, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy sustained (attempt>=2) "
                  + "accepted")
            check(HotUpdater.lastKnownGood(defaults: d)
                  == .init(slot: "slotB", version: v),
                  "sustained confirm promotes lastKnownGood")
            check(HotUpdater.pendingTrial(defaults: d) == nil
                  && HotUpdater.provisionalConfirm(
                        defaults: d) == nil,
                  "promotion clears pending+provisional")
            check(HotUpdater.confirmedShell(defaults: d)?.version
                  == v
                  && HotUpdater.confirmedShell(defaults: d)?
                    .shellVersion == fx.shell,
                  "promotion records confirmedShell (G4)")
            check(HotUpdater.everActivatedVersions(defaults: d)
                    .contains(v),
                  "promotion records everActivated")
            check(HotUpdater.highestInstalledRecord(
                    defaults: d)
                  == .init(version: v, canonicalHash: hash),
                  "promotion backfills highestInstalled hash")
            check(!HotUpdater.confirmHealthy(
                    version: next, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy version mismatch refused")
            check(!HotUpdater.confirmHealthy(
                    version: "bundled", shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy bundled refused")
        }
        do {
            // 拼湊 state（LKG 指向他版、無 pending）不得藉
            // 確認洗成 lastKnownGood。
            let d = freshDefaults()
            setRawState(d, slot: "slotB", version: v)
            d.set("slotA|\(next)",
                  forKey: HotUpdater.lastKnownGoodKey)
            _ = d.synchronize()
            check(!HotUpdater.confirmHealthy(
                    version: v, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy without install provenance "
                  + "refused")
            check(HotUpdater.lastKnownGood(defaults: d)?.version
                  == next,
                  "refused confirm does not overwrite LKG")
        }
        do {
            let d = freshDefaults()
            setRawState(d, slot: "slotB", version: v)
            setPending(d, slot: "slotB", version: v,
                       attempts: 2, firstEpoch: now)
            HotUpdater.recordFailedVersion(v, defaults: d)
            check(!HotUpdater.confirmHealthy(
                    version: v, shellVersion: fx.shell,
                    bundledVersion: fx.bundled, defaults: d),
                  "confirmHealthy failed version refused")
        }

        // --- rollback ---
        do {
            let d = freshDefaults()
            check(HotUpdater.rollbackActiveState(
                    shellVersion: fx.shell,
                    bundledVersion: fx.bundled,
                    expectedVersion: v, reason: .packFault,
                    defaults: d) == .alreadyBundled,
                  "rollback alreadyBundled on fresh state")
        }
        do {
            let d = freshDefaults()
            setRawState(d, slot: "slotB", version: v)
            check(HotUpdater.rollbackActiveState(
                    shellVersion: fx.shell,
                    bundledVersion: fx.bundled,
                    expectedVersion: next, reason: .packFault,
                    defaults: d)
                  == .versionMismatch(current: v),
                  "rollback expectedVersion mismatch refused")
            check(HotUpdater.readState(defaults: d).version == v
                  && !HotUpdater.isFailedVersion(
                        v, defaults: d),
                  "mismatched rollback touches nothing")
        }
        do {
            let d = freshDefaults()
            setRawState(d, slot: "slotB", version: v)
            setPending(d, slot: "slotB", version: v,
                       attempts: 1, firstEpoch: now)
            check(HotUpdater.rollbackActiveState(
                    shellVersion: fx.shell,
                    bundledVersion: fx.bundled,
                    expectedVersion: v, reason: .packFault,
                    defaults: d)
                  == .returnedToBundled(recordedFailed: true),
                  "rollback packFault without LKG returns "
                  + "to bundled")
            check(HotUpdater.readState(defaults: d).version
                  == "bundled",
                  "packFault rollback state is bundled")
            check(HotUpdater.isFailedVersion(v, defaults: d),
                  "packFault rollback records failed version")
            check(HotUpdater.pendingTrial(defaults: d) == nil,
                  "packFault rollback clears pending")
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "packFault version reinstall blocked")
        }

        // --- pendingTrial clamp 解析（主程序，不燒 one-shot）---
        do {
            let d = freshDefaults()
            setRawPending(d, "slotB|\(v)|999|-5")
            check(HotUpdater.pendingTrial(defaults: d)?.attempts
                  == HotUpdater.pendingTrialAttemptsCap
                  && HotUpdater.pendingTrial(defaults: d)?
                    .firstEpoch == 0,
                  "pendingTrial clamps attempts, discards "
                  + "negative firstEpoch")
            setRawPending(d, "slotB|\(v)|1|nan")
            check(HotUpdater.pendingTrial(defaults: d)?
                    .firstEpoch == 0
                  && HotUpdater.corruptStateKeys(defaults: d)
                    .isEmpty,
                  "pendingTrial discards NaN firstEpoch, "
                  + "not corrupt")
            setRawPending(d, "slotB|\(v)|-1|123")
            check(HotUpdater.pendingTrial(defaults: d) == nil
                  && HotUpdater.corruptStateKeys(defaults: d)
                    .contains(HotUpdater.pendingTrialKey),
                  "pendingTrial negative attempts is corrupt")
        }

        // --- beginLaunchTrialCheck 子程序（計數/一次性）---
        runPhase("trial", extra: [],
                 distPath: distPath, markerPath: markerPath)
        runPhase("nopending", extra: [],
                 distPath: distPath, markerPath: markerPath)

        // --- G4 殼試用/corrupt 子程序（共享 suite 跨程序）---
        let shellSuite = "ci.hotupdate-state-check."
            + UUID().uuidString
        suiteNames.append(shellSuite)
        do {
            // 舊 state：LKG active、無 pending、無
            // confirmedShell（殼升級首啟視同殼變更）。
            let d = namedDefaults(shellSuite)
            setRawState(d, slot: "slotB", version: v)
            d.set("slotB|\(v)",
                  forKey: HotUpdater.lastKnownGoodKey)
            d.set([v], forKey: HotUpdater.everActivatedKey)
            _ = d.synchronize()
            HotUpdater.recordHighestInstalled(
                version: v, canonicalHash: hash, defaults: d)
        }
        runPhase("shelltrial", extra: [shellSuite],
                 distPath: distPath, markerPath: markerPath)
        runPhase("shellconfirmed", extra: [shellSuite],
                 distPath: distPath, markerPath: markerPath)
        runPhase("shellchange", extra: [shellSuite],
                 distPath: distPath, markerPath: markerPath)
        do {
            let d = namedDefaults(shellSuite)
            setPending(d, slot: "slotB", version: v,
                       attempts: HotUpdater.maxTrialLaunches,
                       firstEpoch: now)
        }
        runPhase("shellexhaust", extra: [shellSuite],
                 distPath: distPath, markerPath: markerPath)
        let corruptSuite = "ci.hotupdate-state-check."
            + UUID().uuidString
        suiteNames.append(corruptSuite)
        do {
            let d = namedDefaults(corruptSuite)
            setRawState(d, slot: "slotB", version: v)
            d.set("slotB|\(v)",
                  forKey: HotUpdater.lastKnownGoodKey)
            d.set([v], forKey: HotUpdater.everActivatedKey)
            _ = d.synchronize()
            setRawPending(d, "slotB|\(v)|notanint|123")
        }
        runPhase("corruptpending", extra: [corruptSuite],
                 distPath: distPath, markerPath: markerPath)
        runPhase("hugepending", extra: [],
                 distPath: distPath, markerPath: markerPath)
        runPhase("epochpending", extra: [],
                 distPath: distPath, markerPath: markerPath)

        // --- beginLaunchTrialCheck 耗盡自動回退（主程序
        // 唯一一次呼叫；之後 v 被本次抑制，案例順序勿調）---
        let exhaustedSuite = "ci.hotupdate-state-check."
            + UUID().uuidString
        suiteNames.append(exhaustedSuite)
        do {
            let d = namedDefaults(exhaustedSuite)
            setRawState(d, slot: "slotB", version: v)
            setPending(d, slot: "slotB", version: v,
                       attempts: HotUpdater.maxTrialLaunches,
                       firstEpoch: now)
            let outcome = HotUpdater.beginLaunchTrialCheck(
                shellVersion: fx.shell,
                bundledVersion: fx.bundled, defaults: d)
            check(outcome == .autoRolledBack(from: v,
                                             to: "bundled"),
                  "trial exhaustion auto-rolls back to bundled")
            check(HotUpdater.readState(defaults: d).version
                  == "bundled"
                  && HotUpdater.pendingTrial(defaults: d)
                    == nil,
                  "exhaustion clears pending, state bundled")
            check(HotUpdater.trialExhaustionCount(
                    v, defaults: d) == 1,
                  "exhaustion recorded once")
            check(HotUpdater.isTrialCoolingDown(
                    v, defaults: d),
                  "exhaustion enters cooldown")
            check(!HotUpdater.isFailedVersion(v, defaults: d),
                  "exhaustion is not packFault (good pack "
                  + "not permanently killed)")
            check(HotUpdater.isSuppressedForSession(v),
                  "exhaustion suppresses version this session")
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "immediate reinstall during cooldown blocked")
            // 模擬冷卻結束（回撥耗盡時刻），重啟後同內容
            // 重裝放行由 reinstall phase 驗。
            let past = Int(now
                - HotUpdater.trialCooldownSeconds - 3600)
            d.set([v: "1|\(past)"],
                  forKey: HotUpdater.trialExhaustionKey)
            _ = d.synchronize()
            check(!HotUpdater.isTrialCoolingDown(
                    v, defaults: d),
                  "cooldown ends after trialCooldownSeconds")
        }

        // --- transient rollback：只抑制本次、不永久封殺 ---
        let transientSuite = "ci.hotupdate-state-check."
            + UUID().uuidString
        suiteNames.append(transientSuite)
        do {
            let d = namedDefaults(transientSuite)
            setRawState(d, slot: "slotB", version: v)
            setPending(d, slot: "slotB", version: v,
                       attempts: 1, firstEpoch: now)
            check(HotUpdater.rollbackActiveState(
                    shellVersion: fx.shell,
                    bundledVersion: fx.bundled,
                    expectedVersion: v, reason: .transient,
                    defaults: d)
                  == .returnedToBundled(recordedFailed: false),
                  "rollback transient returns to bundled "
                  + "without recording failure")
            check(!HotUpdater.isFailedVersion(v, defaults: d),
                  "transient rollback does not record failed")
            check(HotUpdater.transientRollbackRecord(
                    defaults: d)?.canonicalHash == hash,
                  "transient rollback records same-content "
                  + "reinstall permit hash")
            check(HotUpdater.pendingTrial(defaults: d) == nil,
                  "transient rollback clears pending")
            check(HotUpdater.installGate(
                    version: v, canonicalHash: hash,
                    defaults: d)
                  == .replayBlocked(highest: v),
                  "same-session reinstall still blocked "
                  + "(suppressed until restart)")
        }

        // --- 重啟後重裝放行（子程序）---
        runPhase("reinstall",
                 extra: [transientSuite, exhaustedSuite],
                 distPath: distPath, markerPath: markerPath)
    }
}
