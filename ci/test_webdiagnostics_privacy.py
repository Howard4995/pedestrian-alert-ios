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
        for prefix in ('"map v="', '"mapDrop "',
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
