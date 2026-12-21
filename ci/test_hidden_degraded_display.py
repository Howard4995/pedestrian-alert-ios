#!/usr/bin/env python3
"""Howard 定案不顯示五項降級廢話漏出修復測試。

五項：聲音0、幾何與深度不一致、框底裁切、落差無法
評估、障礙物過多（含飽和變體）。視覺不顯示不計數，
VO 改短句，安全閘門（degraded/directionBlocked/DTO
本體）不濾不放行。

JS 路徑以 node 實跑 bridge.js 抽出的顯示函式餵五項；
Swift 無 swiftc 可跑，以靜態契約斷言組裝點全走單一
predicate 且閘門原文不變。

用法：python3 ci/test_hidden_degraded_display.py [-v]
"""
import re
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = ROOT / "Sources" / "WarningEngine.swift"
CONTENT = ROOT / "App" / "ContentView.swift"
BRIDGE = ROOT / "WebUI" / "bridge.js"
INDEX = ROOT / "WebUI" / "index.html"
WEB_BRIDGE = ROOT / "Sources" / "WebBridge.swift"

HIDDEN_TEXTS = [
    "音量為 0，警告聲聽不到，請調高音量或靠震動",
    "幾何與深度不一致，取較近",
    "框底裁切，距離不超過盲區",
    "落差偵測無法評估，路面落差可能漏檢",
    "障礙物過多或近距目標未確認，部分可能未列入",
    # 飽和變體（障礙物過多同類）
    "前方寬塊阻擋被拒絕判讀，該側不可判淨空，部分可能未列入",
    "近距深度飽和，近距離障礙可能未列入",
]
NEEDLES = ["音量為 0", "警告聲聽不到", "幾何與深度不一致",
           "框底裁切", "落差", "障礙物過多",
           "前方寬塊阻擋被拒絕判讀", "近距深度飽和",
           "障礙飽和", "部分可能未列入"]


def extract_js_function(src, name):
    """抽 bridge.js 內 function name(...) {...} 全文
    （brace 配對，字串/regex 內的 brace 本檔目標函式
    無此情形）。"""
    m = re.search(r"function " + re.escape(name) + r"\s*\(",
                  src)
    assert m, name
    start = m.start()
    brace = src.index("{", m.end())
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[start:i + 1]
    raise AssertionError(name)


class TestHiddenDegradedJS(unittest.TestCase):
    def test_js_display_paths_hide_five(self):
        node = shutil.which("node")
        if node is None:
            self.skipTest("node 不在 PATH")
        src = BRIDGE.read_text(encoding="utf-8")
        # HIDDEN_DEGRADED_RE 常數行一併抽出
        m = re.search(r"var HIDDEN_DEGRADED_RE =\s*\n?\s*/[^;]+;",
                      src)
        self.assertIsNotNone(m)
        parts = [m.group(0)]
        for name in ("hiddenDegradedSegment",
                     "visibleDegradedText",
                     "degradedReasonItems",
                     "effectiveBannerText",
                     "effectiveNearestSub",
                     "shortBannerText"):
            parts.append(extract_js_function(src, name))
        harness = "\n".join(parts) + r"""
function isNum(x) { return typeof x === "number" && isFinite(x); }
// degradedShortReason stub：只反映 displayOnly 首項
// （真函式的 JS 前置檢查非本測試範圍）。
function degradedShortReason(p) {
  var items = degradedReasonItems(p, true);
  return items.length ? items[0].short : null;
}
var fail = 0;
function check(name, cond, extra) {
  if (!cond) { fail++; console.log("FAIL", name, extra); }
}
var NEEDLES = ["音量為 0", "警告聲聽不到", "幾何與深度不一致",
  "框底裁切", "落差", "障礙物過多", "前方寬塊阻擋被拒絕判讀",
  "近距深度飽和", "障礙飽和", "部分可能未列入"];
function clean(t) {
  return NEEDLES.every(function (n) {
    return String(t).indexOf(n) < 0; });
}
var hidden = [
  "音量為 0，警告聲聽不到，請調高音量或靠震動",
  "幾何與深度不一致，取較近",
  "框底裁切，距離不超過盲區",
  "落差偵測無法評估，路面落差可能漏檢",
  "障礙物過多或近距目標未確認，部分可能未列入",
  "前方寬塊阻擋被拒絕判讀，該側不可判淨空，部分可能未列入",
  "近距深度飽和，近距離障礙可能未列入"];
var shorts = ["聲音不可用", "未全覆蓋", "未全覆蓋",
  "落差不可評估", "障礙飽和", "障礙飽和", "障礙飽和"];
var p = { degradedReasons: hidden.map(function (t, i) {
    return { id: "h" + i, severity: 5, short: shorts[i],
      text: t, blocksDirection: true }; }),
  degradedReasonTexts: hidden.slice() };
// 顯示清單：五項＋變體全不列不計數
check("displayEmpty",
  degradedReasonItems(p, true).length === 0,
  JSON.stringify(degradedReasonItems(p, true)));
// 安全判定未濾清單：本體不濾、計數不變（閘門不放行）
check("unfilteredKept",
  degradedReasonItems(p).length === hidden.length &&
  degradedReasonItems(p).every(function (it) {
    return it.blocksDirection; }));
// 混合文案切段濾：可見段保留計一項，隱藏段消失
var pMix = { degradedReasons: [
  { id: "mix", severity: 5, short: "落差不可評估",
    text: "左側深度覆蓋不足，不往左閃避；落差偵測無法評估",
    blocksDirection: true },
  { id: "low", severity: 5, short: "未全覆蓋",
    text: "音量過低，警告聲可能聽不到",
    blocksDirection: false }],
  degradedReasonTexts: [] };
var mix = degradedReasonItems(pMix, true);
check("mixedKeptVisibleSegment",
  mix.length === 2 && clean(mix[0].text) &&
  mix[0].text.indexOf("左側深度覆蓋不足") >= 0 &&
  clean(mix[0].short),
  JSON.stringify(mix));
// 音量過低（非 0）保留顯示計數
check("lowVolumeKept",
  mix.some(function (it) {
    return it.text.indexOf("音量過低") >= 0; }));
// effectiveNearestSub fallback：每項餵入不照留原文
hidden.forEach(function (t, i) {
  var out = effectiveNearestSub(
    { nearestSub: t, degradedReasons: [],
      degradedReasonTexts: [] }, null);
  check("subFallback" + i,
    out === "仍請自己看路" && clean(out), out);
});
var subMix = effectiveNearestSub(
  { nearestSub: "地面幾何；框底裁切，距離不超過盲區",
    degradedReasons: [], degradedReasonTexts: [] }, null);
check("subMixedKeepsVisible",
  subMix === "地面幾何" && clean(subMix), subMix);
var subLow = effectiveNearestSub(
  { nearestSub: "音量過低，警告聲可能聽不到",
    degradedReasons: [], degradedReasonTexts: [] }, null);
check("subLowVolumeKept",
  subLow.indexOf("音量過低") >= 0, subLow);
// effectiveBannerText 防禦濾
hidden.forEach(function (t, i) {
  var out = effectiveBannerText(
    { bannerText: t, degradedReasons: [],
      degradedReasonTexts: [] }, { eff: "caution" });
  check("banner" + i, clean(out), out);
});
// shortBannerText 計數不含五項
var pBanner = { level: "degraded", isRunning: true,
  gateReady: true, nearestTitle: "未確認前方淨空",
  nearestSub: hidden.join(" · "),
  degradedReasons: p.degradedReasons,
  degradedReasonTexts: hidden.slice() };
var short = shortBannerText(pBanner,
  { eff: "degraded", green: false }, false);
check("shortBannerNoCountNoNeedle",
  clean(short) && short.indexOf("降級") < 0, short);
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
"""
        r = subprocess.run([node, "-e", harness],
                           capture_output=True, text=True,
                           timeout=60)
        self.assertEqual(r.returncode, 0,
                         r.stdout + r.stderr)
        self.assertIn("ALL PASS", r.stdout)


class TestHiddenDegradedSwiftStatic(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = ENGINE.read_text(encoding="utf-8")
        cls.content = CONTENT.read_text(encoding="utf-8")
        cls.bridge = BRIDGE.read_text(encoding="utf-8")
        cls.index = INDEX.read_text(encoding="utf-8")

    def test_single_predicate_needles(self):
        self.assertIn("enum HiddenDegradedDisplay",
                      self.engine)
        for needle in NEEDLES:
            self.assertIn('"%s"' % needle, self.engine)
            self.assertIn(needle, self.bridge)
        # 三份舊針不一致已收斂：無各自 hiddenNeedles
        self.assertNotIn("hiddenNeedles", self.engine)
        self.assertNotIn("hiddenNeedles", self.content)
        # ContentView 舊錯針不再出現
        self.assertNotIn('"落差無法評估"', self.content)

    def test_compose_sub_and_direction_blocked(self):
        i = self.engine.index("func composeSub")
        body = self.engine[i:i + 2600]
        self.assertIn("HiddenDegradedDisplay.visibleText",
                      body)
        self.assertIn("HiddenDegradedDisplay\n"
                      "                    .visibleTexts"
                      "(directionBlocked)", body)
        self.assertIn('? "不給閃避方向"', body)
        self.assertIn("visibleCount", body)

    def test_sound_appends_filtered(self):
        # 三處 append 顯示前濾（onDegradationChange/
        # subParts/warn 失敗），degraded 本體照進
        self.assertGreaterEqual(
            self.engine.count("let visibleReason = "
                              "HiddenDegradedDisplay"), 3)
        self.assertIn("degradedReasons.append(reason)",
                      self.engine)

    def test_pip_banner_filtered(self):
        i = self.engine.index("private func "
                              "updatePiPWarningBanner")
        body = self.engine[i:i + 9000]
        self.assertIn(".visibleTexts(degradedReasons)",
                      body)
        self.assertIn("if !visibleDegraded.isEmpty", body)

    def test_contentview_display_and_safety(self):
        self.assertIn("degradedReasonsUnfiltered",
                      self.content)
        # 安全判定讀未濾來源防假綠
        i = self.content.index("private var "
                               "fallbackBannerColor")
        self.assertIn("degradedReasonsUnfiltered.isEmpty",
                      self.content[i:i + 1200])
        # instant 替身處理
        self.assertIn('reason == "警告聲音不可用"',
                      self.content)
        self.assertIn("engine.soundDegradationReason",
                      self.content)
        # 備援防禦濾
        self.assertIn("fallbackNearestSubText",
                      self.content)
        self.assertNotIn(" Text(engine.state.nearestSub)",
                         self.content)

    def test_voiceover_short_sentences(self):
        for sentence in (
                "音量為0，警告聲聽不到，請調高音量",
                "已很近，距離可能更近",
                "落差可能漏檢，不給閃避方向，請停下確認地面",
                "可能還有未列入障礙，不給閃避方向，請停下確認"):
            self.assertIn(sentence, self.engine)
        # 框底太近盲區不重複
        self.assertIn("alreadyTooCloseBlind", self.engine)
        self.assertIn('contains("太近")', self.engine)
        # 播報 key：濾後集合＋短句類別首次出現
        i = self.engine.index(
            "private func noteAccessibilityDegradedState")
        body = self.engine[i:i + 3200]
        self.assertIn("visibleKey", body)
        self.assertIn("newCategoryAppeared", body)
        self.assertIn("voiceOverHiddenCategories", body)
        # accessibilityText 不再全文列 degraded
        j = self.engine.index("var accessibilityText")
        abody = self.engine[j:j + 2200]
        self.assertIn("visibleTexts", abody)
        self.assertIn("voiceOverHiddenShortSentences",
                      abody)
        self.assertNotIn("degradedReasonItems.map(\\.text)\n"
                         "                    .joined",
                         abody)

    def test_gate_unchanged(self):
        # degraded/directionBlocked 本體原文不濾
        for line in (
                'degraded.append("障礙物過多或近距目標未確認，'
                '部分可能未列入")',
                'directionBlocked.append("障礙物過多或近距'
                '目標未確認")',
                'degraded.append("落差偵測無法評估，'
                '路面落差可能漏檢")',
                'directionBlocked.append("落差偵測無法評估")',
                'direction = !directionBlocked.isEmpty '
                '? "stop"',
                "&& degraded.isEmpty"):
            self.assertIn(line, self.engine)
        # DTO 本體不濾（JS displayOnly 才濾）
        dto = WEB_BRIDGE.read_text(encoding="utf-8")
        self.assertIn("degradedReasons: "
                      "degradedReasonItems.map", dto)

    def test_idle_and_defaults_and_permaudio(self):
        idle = re.search(
            r'id="idleMsg">(.*?)</div>', self.index, re.S)
        self.assertIsNotNone(idle)
        body = idle.group(1)
        self.assertEqual(body.count("<p"), 2, body)
        self.assertIn("未偵測，不會警告。按下方啟動鏡頭",
                      body)
        self.assertIn("輔助警告，不能取代自己看路", body)
        self.assertIn("距離未校準前僅供參考", body)
        self.assertIn("影像不上傳；若前方車路開啟，"
                      "偵測中查詢座標會送至 Overpass", body)
        self.assertIn(
            'var nearestSub: String = '
            '"未偵測，不會警告。按下方啟動鏡頭。"',
            self.engine)
        self.assertNotIn("未就緒（音量/中斷）", self.bridge)
        self.assertIn('"未就緒"', self.bridge)


if __name__ == "__main__":
    unittest.main()
