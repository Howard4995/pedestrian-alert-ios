#!/usr/bin/env python3
"""I5：WebDiagnostics 隱私落盤契約靜態測試。

- 車路 map 行/roadSummary/drop 計數純記憶體，不進落盤
  snapshot 序列化、不觸發落盤寫入；舊快照還原過濾並改寫。
- 非位置診斷行維持 7 天落盤；persist 節流 5 秒、目錄
  建立/備份排除旗標只設一次、維持同步寫。
- OSLog 無逐行診斷寫入，只留失敗事件。
- clearAll 失敗浮現（回傳 Bool + clearError），
  clearMapDiagnostics 供清除 log 一併清記憶體 map 部分。
- 定位字串（Info.plist/project.yml 逐值一致）揭露座標送
  Overpass、車路診斷僅記憶體、其他診斷本機 7 天可清除。
- 啟動還原硬化（G3）：快照檔 512KB 上限超限刪檔回
  nil、解碼後先 suffix(maxLines) 再 TTL/過濾、v1.38
  舊格式 map status= 前綴 purge 生效、摘要欄位還原
  與 setter 截斷 640 字。
"""
import pathlib
import plistlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
DIAG = (ROOT / "Sources/WebDiagnostics.swift").read_text()


def func_body(src, signature):
    """取函式本體（signature 起至下一個同層 func 前）。"""
    start = src.index(signature)
    rest = src[start + len(signature):]
    nxt = re.search(r"\n    (?:private |@discardableResult\n    )?"
                    r"func ", rest)
    return rest[:nxt.start()] if nxt else rest


class MapDiagnosticsMemoryOnly(unittest.TestCase):
    def test_snapshot_serialization_excludes_map(self):
        persist = func_body(DIAG, "private func persistNow()")
        # snapshot 只帶落盤流 lines，map 欄位一律 nil。
        self.assertIn("lines: lines,", persist)
        self.assertIn("roadSummary: nil,", persist)
        self.assertIn("mapDropCounts: nil)", persist)
        self.assertNotIn("roadSummary: roadSummary", DIAG)
        self.assertNotIn("mapDropCounts: mapDropCounts", DIAG)
        code = "\n".join(
            ln for ln in persist.splitlines()
            if not ln.strip().startswith("//"))
        self.assertNotIn("mapLines", code)

    def test_map_lines_go_to_memory_stream(self):
        log = func_body(DIAG, "func log(_ message: String)")
        for prefix in ('"map v="', '"map status="',
                       '"mapDrop "',
                       '"mapDropRecovered "'):
            self.assertIn(prefix, DIAG)
        map_branch = log[log.index("isMapMessage(flat)"):]
        map_branch = map_branch[:map_branch.index(
            "if flat == lastMessage")]
        self.assertIn("mapLines.append", map_branch)
        # map 行不得觸發落盤寫入。
        self.assertNotIn("schedulePersist", map_branch)
        self.assertNotIn("persistNow", map_branch)
        # 非 map 行維持落盤流＋節流寫。
        self.assertIn("lines.append", log)
        self.assertIn("schedulePersist()", log)

    def test_road_summary_and_drops_memory_only(self):
        summary = func_body(DIAG, "func setRoadSummary")
        self.assertNotIn("schedulePersist", summary)
        self.assertNotIn("persistNow", summary)
        # 還原不採用舊版落盤 map 部分，且同步改寫清除。
        self.assertNotIn("roadSummary = snapshot.roadSummary",
                         DIAG)
        self.assertIn("legacyMapPurged", DIAG)
        self.assertIn(
            "lines = snapshot.lines.filter { !Self.isMapLine($0) }",
            DIAG)

    def test_clear_map_diagnostics_interface(self):
        body = func_body(DIAG, "func clearMapDiagnostics()")
        for needle in ("mapLines = []", "roadSummary = nil",
                       "mapDropCounts = [:]"):
            self.assertIn(needle, body)
        self.assertNotIn("persistNow", body)
        clear = func_body(DIAG, "func clearAll() -> Bool")
        self.assertIn("clearMapDiagnostics()", clear)


class ClearFailureSurfaces(unittest.TestCase):
    def test_clear_all_returns_and_publishes_error(self):
        self.assertIn(
            "@Published private(set) var clearError: String?",
            DIAG)
        clear = func_body(DIAG, "func clearAll() -> Bool")
        self.assertIn("return deleted", clear)
        self.assertIn("clearError = \"診斷快照清除失敗", clear)
        self.assertIn("clearError = nil", clear)
        # 刪檔確認不存在才算成功，不 try? 吞錯。
        delete = func_body(
            DIAG, "private static func deleteSnapshotFile() -> Bool")
        self.assertIn("return false", delete)
        self.assertIn("fileExists", delete)


class OSLogAndPerf(unittest.TestCase):
    def test_no_per_line_oslog(self):
        self.assertNotIn("logger.info", DIAG)
        self.assertNotIn("logger.debug", DIAG)
        # 只留失敗事件。
        self.assertEqual(DIAG.count("logger.error"), 2)

    def test_persist_throttle_and_one_time_setup(self):
        self.assertIn("5_000_000_000", DIAG)
        self.assertNotIn("500_000_000", DIAG.replace(
            "5_000_000_000", ""))
        persist = func_body(DIAG, "private func persistNow()")
        self.assertIn("if !snapshotDirectoryPrepared", persist)
        self.assertEqual(persist.count("createDirectory"), 1)
        self.assertEqual(
            persist.count("isExcludedFromBackup"), 1)
        # 維持同步寫（atomic），不改非同步。
        self.assertIn(".atomic", persist)

    def test_dead_cause_sync_persist_kept(self):
        for sig in ("func setCause", "func setContentRuleError"):
            self.assertIn("persistNow()", func_body(DIAG, sig))
        self.assertIn(
            "static let logRetentionSeconds: TimeInterval "
            "= 7 * 24 * 60 * 60", DIAG)


class SnapshotRestoreHardening(unittest.TestCase):
    """G3：loadSnapshot 大小上限/suffix 順序/舊格式
    前綴/摘要截斷。"""

    def test_snapshot_size_cap_deletes_and_returns_nil(self):
        self.assertIn(
            "private static let maxSnapshotBytes = 512 * 1024",
            DIAG)
        load = func_body(
            DIAG, "private static func loadSnapshot(")
        # 先查檔案大小再讀檔：超限不整檔讀入解碼。
        self.assertLess(load.index("attributesOfItem"),
                        load.index("Data(contentsOf:"))
        self.assertIn("fileSize <= maxSnapshotBytes", load)
        # 讀入後再驗一次（競態），兩處超限都刪檔回 nil。
        self.assertIn("data.count <= maxSnapshotBytes", load)
        self.assertEqual(load.count("deleteSnapshotFile()"), 2)
        self.assertGreaterEqual(load.count("return nil"), 4)

    def test_suffix_before_ttl_and_filter(self):
        load = func_body(
            DIAG, "private static func loadSnapshot(")
        # 解碼後先 suffix(maxLines) 截尾，行數有界才
        # 交 restoreSnapshot 做 TTL/逐行過濾。
        self.assertLess(load.index("JSONDecoder().decode"),
                        load.index("suffix(maxLines)"))
        init = func_body(DIAG, "private func restoreSnapshot() {")
        self.assertLess(
            init.index("Self.loadSnapshot("),
            init.index("Self.isExpired(savedAt"))
        self.assertLess(
            init.index("Self.loadSnapshot("),
            init.index("snapshot.lines.filter"))
        # 截掉行計入 droppedLines 不靜默丟，竄改計數
        # 夾非負有界防溢位。
        self.assertIn("+ excess", load)
        self.assertIn("max(0, snapshot.droppedLines)", load)
        self.assertIn("1_000_000", load)
        # 還原單行截 700（合法行 26+640 不傷）。
        self.assertIn(
            "private static let maxRestoredLineLength = 700",
            DIAG)
        self.assertIn("prefix(maxRestoredLineLength)", load)

    def test_legacy_map_status_prefix_purges(self):
        # 從 isMapMessage 本體抽前綴做分類驗算（不抄
        # 一份 Python 副本假綠）：v1.38 舊格式須命中，
        # 非 map 行不得誤殺。
        start = DIAG.index(
            "private static func isMapMessage")
        segment = DIAG[start:DIAG.index(
            "private static func isMapLine", start)]
        prefixes = re.findall(
            r'hasPrefix\("([^"]+)"\)', segment)
        self.assertIn("map status=", prefixes)

        def is_map(message):
            return any(message.startswith(p)
                       for p in prefixes)

        for message in (
                "map status=off nearest=3.2 acc=5",
                "map v=1 status=off",
                "mapDrop consumer=dto reason=stale total=1",
                "mapDropRecovered consumer=dto reason=stale"):
            self.assertTrue(is_map(message), message)
        for message in (
                "ready=已 ready",
                "DeadBridgeCause=jsFreeze",
                "maple status=off",
                "--- App 重啟，還原上次診斷 log（3 行）---"):
            self.assertFalse(is_map(message), message)
        # suffix 截掉的頭部含 map 行（含舊格式）也要
        # 同步改寫清除，不等 5 秒節流留檔上。
        load = func_body(
            DIAG, "private static func loadSnapshot(")
        self.assertIn("droppedLegacyMapLines", load)
        self.assertIn("isMapLine($0)", load)
        init = func_body(DIAG, "private func restoreSnapshot() {")
        self.assertIn(
            "loaded.droppedLegacyMapLines", init)
        legacy_branch = init[init.index(
            "if legacyMapPurged {"):]
        self.assertIn("persistNow()", legacy_branch)

    def test_summary_fields_truncated_on_restore(self):
        self.assertIn(
            "private static let maxSummaryLength = 640", DIAG)
        helper_start = DIAG.index(
            "private static func truncatedSummary(")
        helper = DIAG[helper_start:DIAG.index(
            "持久化快照", helper_start)]
        self.assertIn("prefix(maxSummaryLength)", helper)
        # 換行壓平防偽造匯出標頭行。
        self.assertIn('replacingOccurrences(of: "\\n"',
                      helper)
        load = func_body(
            DIAG, "private static func loadSnapshot(")
        for field in ("lastCause", "contentRuleError",
                      "documentURL", "readyState",
                      "ackState", "hotUpdateState"):
            self.assertIn(
                f"truncatedSummary(snapshot.{field})", load,
                field)
        # setter 同上限截斷，落盤不再超大小上限。
        for sig in ("func setCause", "func setContentRuleError",
                    "func setDocumentURL", "func setReady",
                    "func setHotUpdate", "func setAck"):
            self.assertIn("Self.truncatedSummary(",
                          func_body(DIAG, sig), sig)


class LocationDisclosure(unittest.TestCase):
    def test_location_string_sync_and_content(self):
        info = plistlib.loads(
            (ROOT / "App/Info.plist").read_bytes())
        yml = (ROOT / "project.yml").read_text()
        yml_loc = re.search(
            r"NSLocationWhenInUseUsageDescription: (.+)",
            yml).group(1).strip()
        loc = info["NSLocationWhenInUseUsageDescription"]
        self.assertEqual(yml_loc, loc)
        for needle in ("送至 Overpass", "僅保留在記憶體",
                       "不寫入本機檔案", "App 重啟即消失",
                       "其他非位置診斷 log 則保存在本機 7 天",
                       "立即清除"):
            self.assertIn(needle, loc)
        # 無無條件「不上傳」涵蓋座標：座標上傳有明示例外，
        # 「不上傳座標」只限定自動步速本身。
        self.assertIn("該功能本身只在本機計算、不上傳座標", loc)

    def test_privacy_manifest(self):
        priv = plistlib.loads(
            (ROOT / "ci/PrivacyInfo.xcprivacy").read_bytes())
        collected = priv["NSPrivacyCollectedDataTypes"]
        self.assertEqual(len(collected), 1)
        entry = collected[0]
        self.assertEqual(
            entry["NSPrivacyCollectedDataType"],
            "NSPrivacyCollectedDataTypePreciseLocation")
        # 不附帳號/裝置 ID，linked=false 正確。
        self.assertFalse(entry["NSPrivacyCollectedDataTypeLinked"])
        self.assertFalse(
            entry["NSPrivacyCollectedDataTypeTracking"])
        reasons = {
            a["NSPrivacyAccessedAPIType"]:
                a["NSPrivacyAccessedAPITypeReasons"]
            for a in priv["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(
            reasons["NSPrivacyAccessedAPICategoryFileTimestamp"],
            ["C617.1"])


if __name__ == "__main__":
    unittest.main()
