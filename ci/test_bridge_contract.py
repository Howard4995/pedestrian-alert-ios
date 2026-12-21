#!/usr/bin/env python3
"""Swift ↔ Web bridge 零契約測試（A6b，stdlib unittest，ubuntu/macOS 皆可跑）。

用法：python3 ci/test_bridge_contract.py [-v]
  或：python3 -m unittest ci.test_bridge_contract -v

背景：bridge 協定散在四個檔案、沒有任何自動對照——
  Sources/WebBridge.swift        gate type 白名單（knownTypes）、
                                 WebUIPayload CodingKeys/encode、
                                 evaluateJavaScript 入口 PedestrianUI.render
  Sources/WebMessageHandler.swift handlerName、handle() switch、
                                 knownSettingKeys、applySettings 夾值範圍
  WebUI/bridge.js                send({type:...})、settingEls 設定表、
                                 validatePayload、$("id") DOM 存取、
                                 window.PedestrianUI 入口
  WebUI/index.html               DOM id、設定 input 的 min/max/type
任一邊改名/加欄/改範圍而另一邊沒跟上，真機上就是訊息被 gate 靜默丟棄、
快照被 validatePayload 整包打回 stale、或 $("id") 回 null 後 render throw
——而且全是靜默失敗。本測試把四邊的契約面抽出來逐項對照，漂移即紅：

  1. 訊息 type：JS 實際送出的 type（含三元式兩分支與 ack 的 msg 變數）
     == gate knownTypes == handler switch case == 協定 v1 定版集合。
  2. 設定鍵：knownSettingKeys == WebUIPayload.Settings 欄位 ==
     applySettings 讀的 values 鍵 == bridge.js settingEls 鍵 ==
     validatePayload 驗的 s.* 欄位 == 定版 8 鍵；型別（Double/Bool
     ↔ num/bool ↔ input type）與數值範圍（Swift clamp == JS validate
     == HTML min/max）一併對照。
  3. DOM id：bridge.js 引用的 id（$("..")、shown("..")、settingEls
     動態 row[0]）必須全在 index.html 存在；HTML id 不可重複；
     aria-controls/labelledby/describedby、label for 參照必須能解析；
     querySelectorAll 的 class 必須在 HTML 或 JS 產生的 markup 中存在；
     #bev 是 canvas、#btnStart 直接父層是 .actions（index.html 註解契約）。
  4. native↔bridge 對照：handler 名（Swift handlerName == JS
     messageHandlers.<name>，且 postMessage 只有 send() 一處）、
     原生→JS 入口（Swift evaluate 的 PedestrianUI.render == JS
     window.PedestrianUI = {render}，且是唯一 window.* 指派）、
     payload 欄位（頂層/BEV/ObstacleDTO 的 CodingKeys == encode()
     forKey 集合 == JS 實際讀取的 p.*/bevP.*/o.* 欄位）、
     level/levelRaw/障礙顏色對照、ack{seq,gen} 與 settings{values}
     信封鍵、schema 版本 v、index.html 只載 bridge.js + style.css。
  5. node --check WebUI/bridge.js（語法檢查；node 不在 PATH 時 skip，
     不假裝通過——unittest 會顯示 skipped）。

第27項後半另補：巢狀 DTO（SideWall(s)/RoadAhead/BEV/
Obstacle）欄位型別與 nullability 定版、明確 null vs 合成
Encodable 省略 key 語意、node 實跑 validatePayload 行為
（合法/舊殼缺欄/合成省略放行，畸形拒絕，車路 display-only
降級 waiting）、PiP state 契約（事件/結果 enum、雷達誠實
預設、arm/disarm/anchorHosted/updateWarning 轉移、引擎
switch 全覆蓋）。

解析方式刻意錨定宣告位置（knownTypes 字面量、handle() 本體、
CodingKeys enum、settingEls 表…）而非全文關鍵字掃描，註解裡的範例
不會誤入；JS 先去註解（字串/regex literal 感知）再抽取。抽取器本身
另有合成樣本自測（test_extractor_*），防 regex 腐爛後抽到空集合
假綠——真檔抽取也都有數量下限斷言。
"""
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import unittest
from html.parser import HTMLParser
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import static_checks  # noqa: E402  (needle/註解剝除共用)

CI_DIR = Path(__file__).resolve().parent
ROOT = CI_DIR.parent
WEB_BRIDGE_SWIFT = ROOT / "Sources" / "WebBridge.swift"
WEB_HANDLER_SWIFT = ROOT / "Sources" / "WebMessageHandler.swift"
BRIDGE_JS = ROOT / "WebUI" / "bridge.js"
INDEX_HTML = ROOT / "WebUI" / "index.html"

# 協定 v1 定版集合：改協定（加/改名 type 或設定鍵）必須同步改這裡，
# 強迫改動者意識到這是跨邊界變更，不是單檔重構。
EXPECTED_TYPES = {
    "ready", "ack", "start", "stop", "toggleMute",
    "settingsOpen", "settingsClose", "settings", "clearSettings",
    "openNativeControl",
}
EXPECTED_SETTING_KEYS = {
    "phoneHeightM", "longEdgeFovDeg", "depthScale", "walkSpeed",
    "previewOn", "soundOn", "vibrationOn", "depthOn", "perfOn",
}
def require_node(testcase):
    """REQUIRE_NODE=1（CI）時 node 缺席改 fail，不假綠；
    本地無 env 可 skip。"""
    node = shutil.which("node")
    if node is None:
        if os.environ.get("REQUIRE_NODE") == "1":
            testcase.fail("REQUIRE_NODE=1 但 node 不在 PATH")
        testcase.skipTest("node 不在 PATH（本地 skip；"
                          "CI 設 REQUIRE_NODE=1 會 fail）")
    return node


EXPECTED_LEVEL_RAW = {
    "notReady": 0, "degraded": 1, "clear": 2, "caution": 3, "danger": 4,
}


# ---------------------------------------------------------------- 解析工具

def strip_js_comments(src):
    """去掉 JS // 與 /* */ 註解，保留字串與 regex literal 原文。

    regex literal 以「前一個有效字元」啟發式辨識（出現在運算元位置的
    / 是除法，否則是 regex 起點）；bridge.js 的 /[&<>\\"']/ 若不處理，
    裡面的引號會把後續程式碼誤吞成字串。
    """
    out = []
    i, n = 0, len(src)
    prev = ""  # 前一個有效（非空白）字元
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if c == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                i += 1
            continue
        if c == "/" and nxt == "*":
            i += 2
            while i + 1 < n and src[i:i + 2] != "*/":
                if src[i] == "\n":
                    out.append("\n")  # 保留行數，錯誤訊息行號不漂移
                i += 1
            i += 2
            continue
        if c in "\"'`":
            quote = c
            out.append(c)
            i += 1
            while i < n:
                out.append(src[i])
                if src[i] == "\\" and i + 1 < n:
                    out.append(src[i + 1])
                    i += 2
                    continue
                if src[i] == quote:
                    i += 1
                    break
                i += 1
            prev = quote
            continue
        if c == "/" and (prev == "" or prev in "(,=:[!&|?{};+-*%<>^~"):
            # regex literal：掃到未跳脫、且不在 [] 字元類內的 /
            out.append(c)
            i += 1
            in_class = False
            while i < n:
                ch = src[i]
                out.append(ch)
                i += 1
                if ch == "\\" and i < n:
                    out.append(src[i])
                    i += 1
                elif ch == "[":
                    in_class = True
                elif ch == "]":
                    in_class = False
                elif ch == "/" and not in_class:
                    break
                elif ch == "\n":
                    break  # 未閉合 regex（語法錯誤交給 node --check 抓）
            prev = "/"
            continue
        out.append(c)
        if not c.isspace():
            prev = c
        i += 1
    return "".join(out)


def braced_block(src, open_index):
    """回傳 src[open_index]（須為 {）起的配對大括號區塊（含括號本身）。

    字串與註解內的括號不計（Swift/JS 通用近似：字串插值 \\(...) 內
    的引號可能讓掃描短暫錯位，但區塊邊界仍以深度歸零為準，實務上
    本 repo 的目標函式不靠插值內的括號配對）。
    """
    assert src[open_index] == "{", src[open_index:open_index + 40]
    depth = 0
    i, n = open_index, len(src)
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if c == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                i += 1
            continue
        if c == "/" and nxt == "*":
            i += 2
            while i + 1 < n and src[i:i + 2] != "*/":
                i += 1
            i += 2
            continue
        if c in "\"'":
            quote = c
            i += 1
            while i < n:
                if src[i] == "\\":
                    i += 2
                    continue
                if src[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[open_index:i + 1]
        i += 1
    raise AssertionError("unbalanced braces from %r" % src[open_index:open_index + 60])


def function_block(src, anchor):
    """找 anchor（函式簽名片段）後第一個 { 的配對區塊。"""
    idx = src.index(anchor)
    return braced_block(src, src.index("{", idx))


def js_function(src, anchor):
    """抽 JS 函式全文（簽名＋本體），供 node 行為 harness 執行。"""
    idx = src.index(anchor)
    return src[idx:src.index("{", idx)] + function_block(src, anchor)


def swift_string_set(src, decl_name):
    """抽 `let <decl_name>: Set<String> = [ "a", "b" ]` 的字串集合。"""
    m = re.search(re.escape(decl_name) + r"\s*:\s*Set<String>\s*=\s*\[(.*?)\]",
                  src, re.S)
    assert m, "找不到 %s 宣告" % decl_name
    return set(re.findall(r'"([^"]+)"', m.group(1)))


def js_sent_types(js_code):
    """抽 JS 送出的訊息 type：type: "x" 與 type: cond ? "a" : "b"。

    回傳 (types 集合, type: 出現次數)——次數供呼叫端核對每個 type:
    都被抽到，沒有第三種寫法被默默漏掉。
    """
    types = set()
    for m in re.finditer(
            r'\btype\s*:\s*(?:"(\w+)"|[^,}]*?\?\s*"(\w+)"\s*:\s*"(\w+)")',
            js_code):
        types.update(g for g in m.groups() if g)
    return types, len(re.findall(r"\btype\s*:", js_code))


def js_setting_rows(js_code):
    """抽 settingEls 表：[(dom_id, setting_key, "num"|"bool"), ...]。"""
    block = js_code[js_code.index("var settingEls"):]
    block = block[:block.index("];") + 2]
    return re.findall(r'\["(\w+)",\s*"(\w+)",\s*"(num|bool)"\]', block)


def js_dom_ids(js_code, setting_rows):
    """JS 引用的 DOM id：$("..")、shown("..")、settingEls 的 row[0]。"""
    ids = set(re.findall(r'\$\("(\w+)"\)', js_code))
    ids |= set(re.findall(r'\bshown\("(\w+)"', js_code))
    ids |= {row[0] for row in setting_rows}
    return ids


class _IndexParser(HTMLParser):
    """index.html 結構：id -> (tag, attrs, 父層 class)、class 集合、
    aria/for 參照、script/link 資源。註解由 parser 天然跳過。"""

    VOID = {"meta", "link", "input", "br", "hr", "img", "source"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.elements = {}       # id -> (tag, attrs dict, parent class str)
        self.duplicate_ids = []
        self.classes = set()
        self.id_refs = set()     # aria-controls/labelledby/describedby、for
        self.scripts = []
        self.stylesheets = []
        self._stack = []         # (tag, class str)

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        parent_class = self._stack[-1][1] if self._stack else ""
        self.classes.update((a.get("class") or "").split())
        if a.get("id"):
            if a["id"] in self.elements:
                self.duplicate_ids.append(a["id"])
            self.elements[a["id"]] = (tag, a, parent_class)
        for attr in ("aria-controls", "aria-labelledby", "aria-describedby"):
            self.id_refs.update((a.get(attr) or "").split())
        if tag == "label" and a.get("for"):
            self.id_refs.add(a["for"])
        if tag == "script" and a.get("src"):
            self.scripts.append(a["src"])
        if tag == "link" and a.get("rel") == "stylesheet":
            self.stylesheets.append(a.get("href"))
        if tag not in self.VOID:
            self._stack.append((tag, a.get("class") or ""))

    def handle_endtag(self, tag):
        for i in range(len(self._stack) - 1, -1, -1):
            if self._stack[i][0] == tag:
                del self._stack[i:]
                break


def swift_coding_keys(swift, extension_name):
    """某 extension 內的 CodingKeys case 集合與 encode() forKey 集合。"""
    block = function_block(swift, "extension %s {" % extension_name)
    enum_block = function_block(block, "enum CodingKeys")
    keys = set()
    for line in re.findall(r"case ([^\n]+)", enum_block):
        keys.update(k.strip() for k in line.split(",") if k.strip())
    encoded = set(re.findall(r"forKey:\s*\.(\w+)", block))
    return keys, encoded


class BridgeContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bridge_swift = WEB_BRIDGE_SWIFT.read_text(encoding="utf-8")
        cls.handler_swift = WEB_HANDLER_SWIFT.read_text(encoding="utf-8")
        cls.js_raw = BRIDGE_JS.read_text(encoding="utf-8")
        cls.js = strip_js_comments(cls.js_raw)
        cls.html = _IndexParser()
        cls.html.feed(INDEX_HTML.read_text(encoding="utf-8"))
        cls.setting_rows = js_setting_rows(cls.js)
        cls.validate = function_block(cls.js, "function validatePayload(p)")

    # ---------------------------------------------------------- node 語法

    def test_node_check_bridge_js(self):
        node = require_node(self)
        proc = subprocess.run(
            [node, "--check", str(BRIDGE_JS)],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(
            proc.returncode, 0,
            "node --check WebUI/bridge.js 失敗：\n%s%s"
            % (proc.stdout, proc.stderr))

    # ---------------------------------------------------------- 訊息 type

    def test_message_types_three_way(self):
        js_types, type_token_count = js_sent_types(self.js)
        # 每個 type: 都必須被抽到（三元式一處含兩個 type 值、一個 token；
        # 若出現第三種寫法，token 數與抽取處數對不上就紅，不默默漏抽）
        extracted_spots = len(re.findall(
            r'\btype\s*:\s*(?:"\w+"|[^,}]*?\?\s*"\w+"\s*:\s*"\w+")', self.js))
        self.assertEqual(
            extracted_spots, type_token_count,
            "bridge.js 有抽取器不認得的 type: 寫法，請擴充 js_sent_types")
        # 每個 send({...}) 都必須帶 type（send(msg) 是 ack，另在信封測試驗）
        for m in re.finditer(r"\bsend\(\s*\{([^}]*)\}\)", self.js):
            self.assertIn("type:", m.group(1),
                          "send() 物件缺 type：%s" % m.group(0))

        gate_types = swift_string_set(self.bridge_swift, "knownTypes")
        handle_block = function_block(
            self.handler_swift, "private func handle(type:")
        handler_types = set(re.findall(r'case "(\w+)":', handle_block))

        self.assertEqual(js_types, EXPECTED_TYPES,
                         "JS 送出的 type 與協定 v1 定版不符")
        self.assertEqual(gate_types, EXPECTED_TYPES,
                         "WebMessageGate.knownTypes 與定版不符"
                         "（JS 送了會被 gate 靜默丟棄，或 gate 放行無人送的 type）")
        self.assertEqual(handler_types, EXPECTED_TYPES,
                         "WebMessageHandler.handle switch 與定版不符"
                         "（gate 放行但 handler 落 default 忽略，或反之）")

    def test_ack_and_settings_envelope(self):
        # ack{seq,gen}：JS 組 msg 帶 seq、條件補 gen；gate 驗 gen、
        # handler 讀 seq。任一邊改鍵名，paint-ack 會被 gate 全丟。
        self.assertRegex(self.js, r'var msg = \{ type: "ack", seq:')
        self.assertRegex(self.js, r"msg\.gen = ackGen")
        self.assertIn('body["gen"]', self.bridge_swift)
        handle_block = function_block(
            self.handler_swift, "private func handle(type:")
        self.assertIn('body["seq"]', handle_block)
        # settings{values}：JS 送 values、handler 讀 values
        self.assertRegex(self.js, r'send\(\{ type: "settings", values:')
        self.assertIn('body["values"]', handle_block)
        # schema 版本：Swift WebUIPayload.v 預設值 == JS validate 要求
        m = re.search(r"var v: Int = (\d+)", self.bridge_swift)
        self.assertIsNotNone(m, "WebUIPayload 找不到 var v: Int 預設值")
        self.assertIn("p.v !== %s" % m.group(1), self.validate)

    # ---------------------------------------------------------- 設定鍵

    def test_settings_keys_all_sides(self):
        known = swift_string_set(self.handler_swift, "knownSettingKeys")

        settings_struct = function_block(
            self.bridge_swift, "struct Settings: Encodable")
        struct_fields = dict(re.findall(r"var (\w+): (\w+)", settings_struct))

        apply_block = function_block(
            self.handler_swift, "private func applySettings(")
        applied = set(re.findall(r'values\["(\w+)"\]', apply_block))

        js_keys = {row[1] for row in self.setting_rows}
        validated = set(re.findall(r"\bs\.(\w+)", self.validate))
        # render 等處 p.settings.X / last.settings.X 也只能讀已知鍵
        read_via_payload = set(re.findall(
            r"\b(?:p|last)\.settings\.(\w+)", self.js))

        for label, keys in [
                ("knownSettingKeys", known),
                ("WebUIPayload.Settings 欄位", set(struct_fields)),
                ("applySettings values 鍵", applied),
                ("bridge.js settingEls 鍵", js_keys),
                ("validatePayload s.* 欄位", validated)]:
            self.assertEqual(keys, EXPECTED_SETTING_KEYS,
                             "%s 與定版 9 鍵不符" % label)
        self.assertLessEqual(read_via_payload, EXPECTED_SETTING_KEYS,
                             "JS 讀了不存在的 settings 鍵：%s"
                             % (read_via_payload - EXPECTED_SETTING_KEYS))

        # 型別對照：Swift Double↔JS num、Bool↔bool，且同一鍵所有列一致
        kind_by_key = {}
        for _dom_id, key, kind in self.setting_rows:
            self.assertEqual(kind_by_key.setdefault(key, kind), kind,
                             "設定鍵 %s 在 settingEls 型別不一致" % key)
        for key, swift_type in struct_fields.items():
            self.assertEqual(
                kind_by_key[key],
                "num" if swift_type == "Double" else "bool",
                "設定鍵 %s：Swift 型別 %s 與 JS settingEls 型別不符"
                % (key, swift_type))

    def test_settings_ranges_html_js_swift(self):
        # Swift clamp 範圍：applySettings 內每個 values["key"] 之後、
        # 下一個 values[ 之前找 Self.clamp(v, lo, hi)
        apply_block = function_block(
            self.handler_swift, "private func applySettings(")
        swift_ranges = {}
        hits = list(re.finditer(r'values\["(\w+)"\]', apply_block))
        for idx, hit in enumerate(hits):
            end = hits[idx + 1].start() if idx + 1 < len(hits) \
                else len(apply_block)
            m = re.search(r"Self\.clamp\(v,\s*([\d.]+),\s*([\d.]+)\)",
                          apply_block[hit.end():end])
            if m:
                swift_ranges[hit.group(1)] = (float(m.group(1)),
                                              float(m.group(2)))
        # JS validate 範圍：s.key < lo || s.key > hi
        js_ranges = {
            key: (float(lo), float(hi))
            for key, lo, hi in re.findall(
                r"s\.(\w+) < ([\d.]+) \|\| s\.\1 > ([\d.]+)", self.validate)
        }
        numeric_keys = {row[1] for row in self.setting_rows
                        if row[2] == "num"}
        self.assertEqual(set(swift_ranges), numeric_keys,
                         "Swift clamp 覆蓋的數值鍵與 JS num 鍵不符")
        self.assertEqual(js_ranges, swift_ranges,
                         "JS validatePayload 設定範圍與 Swift clamp 不符"
                         "（快照會被整包打回，或 JS 放行原生夾掉的值）")

        # HTML input：num 鍵的每個控制項 min/max 必須等於上述範圍，
        # bool 鍵必須是 checkbox
        for dom_id, key, kind in self.setting_rows:
            self.assertIn(dom_id, self.html.elements,
                          "settingEls 的 #%s 不在 index.html" % dom_id)
            tag, attrs, _parent = self.html.elements[dom_id]
            self.assertEqual(tag, "input", "#%s 不是 input" % dom_id)
            if kind == "bool":
                self.assertEqual(attrs.get("type"), "checkbox",
                                 "#%s（%s）應為 checkbox" % (dom_id, key))
            else:
                self.assertIn(attrs.get("type"), ("number", "range"),
                              "#%s（%s）應為 number/range" % (dom_id, key))
                self.assertEqual(
                    (float(attrs["min"]), float(attrs["max"])),
                    swift_ranges[key],
                    "#%s（%s）HTML min/max 與 Swift clamp/JS validate 不符"
                    % (dom_id, key))

    # ---------------------------------------------------------- DOM id

    def test_dom_ids_referenced_exist(self):
        js_ids = js_dom_ids(self.js, self.setting_rows)
        # 數量下限：抽取器腐爛抽到近空集合時不可假綠
        self.assertGreaterEqual(len(js_ids), 50,
                                "JS DOM id 只抽到 %d 個，抽取器可能已腐爛"
                                % len(js_ids))
        missing = js_ids - set(self.html.elements)
        self.assertEqual(missing, set(),
                         "bridge.js 引用了 index.html 不存在的 id"
                         "（$(id) 回 null，render 會 throw）：%s" % missing)
        self.assertEqual(self.html.duplicate_ids, [],
                         "index.html 有重複 id：%s" % self.html.duplicate_ids)
        dangling = self.html.id_refs - set(self.html.elements)
        self.assertEqual(dangling, set(),
                         "index.html aria/for 參照了不存在的 id：%s" % dangling)

    def test_dom_structure_contract(self):
        # index.html 註解契約：#bev 是 canvas（bridge 取 2d context）、
        # #btnStart 直接父層是 .actions（bridge 以 parentElement 控 inert）
        self.assertEqual(self.html.elements["bev"][0], "canvas")
        self.assertIn("actions",
                      self.html.elements["btnStart"][2].split(),
                      "#btnStart 直接父層必須是 .actions")
        # querySelectorAll(".a,.b") 的 class 必須存在於 HTML，或由 JS
        # 產生的 markup（innerHTML 字串裡的 class="..."）提供
        js_generated_classes = set()
        for attr in re.findall(r'class="([^"]+)"', self.js):
            js_generated_classes.update(attr.split())
        for selector in re.findall(
                r'querySelectorAll\("([.][^"]*)"\)', self.js):
            for cls in re.findall(r"\.([\w-]+)", selector):
                self.assertIn(
                    cls, self.html.classes | js_generated_classes,
                    "querySelectorAll 的 .%s 在 HTML 與 JS markup 都不存在"
                    % cls)

    # ------------------------------------------------- native↔bridge 入口

    def test_handler_name_and_entrypoints(self):
        m = re.search(r'static let handlerName = "(\w+)"', self.handler_swift)
        self.assertIsNotNone(m, "WebMessageHandler 找不到 handlerName")
        handler_name = m.group(1)
        js_handlers = set(re.findall(r"messageHandlers\.(\w+)", self.js))
        self.assertEqual(js_handlers, {handler_name},
                         "JS messageHandlers 名稱與 Swift handlerName 不符")
        # postMessage 只准 send() 一處（單一出口，type 抽取才完整）
        self.assertEqual(len(re.findall(r"\.postMessage\(", self.js)), 1,
                         "bridge.js postMessage 不只一處，繞過 send() 的"
                         "訊息 type 抽取器看不到")
        # 原生→JS 入口：Swift evaluate 的 PedestrianUI.render ==
        # JS 唯一 window.* 指派 window.PedestrianUI = { render: render }
        self.assertIn("window.PedestrianUI.render", self.bridge_swift)
        window_assigns = re.findall(r"\bwindow\.(\w+) =", self.js)
        self.assertEqual(window_assigns, ["PedestrianUI"],
                         "bridge.js window.* 指派應只有 PedestrianUI")
        self.assertRegex(self.js,
                         r"window\.PedestrianUI = \{\s*render: render\s*\}")
        # index.html 只載定版兩檔（熱更新三檔契約的 HTML 側）
        self.assertEqual(self.html.scripts, ["bridge.js"])
        self.assertEqual(self.html.stylesheets, ["style.css"])

    def test_payload_fields_swift_js(self):
        # 頂層：CodingKeys == encode forKey == JS p.* / "x" in p
        top_keys, top_encoded = swift_coding_keys(
            self.bridge_swift, "WebUIPayload")
        js_top = set(re.findall(r"\bp\.(\w+)", self.js))
        js_top |= set(re.findall(r'"(\w+)" in p(?![\w.])',
                                 self.js))
        self.assertGreaterEqual(len(top_keys), 40,
                                "WebUIPayload CodingKeys 只抽到 %d 個"
                                % len(top_keys))
        self.assertEqual(top_encoded, top_keys,
                         "WebUIPayload encode() forKey 與 CodingKeys 不符"
                         "（宣告了但沒編碼，JS 永遠讀不到）")
        # Q5 已落地 roadAheadEnabled（頂層）與
        # bev.coverageReady，兩邊全等不再 pending。
        # F2 起 degradedReasons/degradedReasonTexts
        # （頂層）與 bev.maxCoveredM JS 已消費
        # （validate sanitize＋banner/sub/green/coverage
        # 把關），pending 集合清空、全等不放寬。
        pending_top = set()
        pending_bev = set()
        self.assertEqual(js_top - pending_top,
                         top_keys - pending_top,
                         "JS 讀的 p.* 欄位與 Swift 編碼欄位不符"
                         "（JS 讀不存在欄位得 undefined，或 Swift 送了"
                         "JS 從不讀的欄位——兩邊有一邊改名沒跟上）")

        bev_keys, bev_encoded = swift_coding_keys(
            self.bridge_swift, "WebUIPayload.BEV")
        js_bev = set(re.findall(r"\bbevP\.(\w+)", self.js))
        js_bev |= set(re.findall(r"\bp\.bev\.(\w+)", self.js))
        js_bev |= set(re.findall(r'"(\w+)" in bevP\b', self.js))
        js_bev |= set(re.findall(r'"(\w+)" in p\.bev\b', self.js))
        self.assertEqual(bev_encoded, bev_keys)
        self.assertEqual(js_bev - pending_bev,
                         bev_keys - pending_bev,
                         "JS 讀的 bev 欄位與 Swift BEV 編碼欄位不符")

        obs_keys, obs_encoded = swift_coding_keys(
            self.bridge_swift, "WebUIPayload.ObstacleDTO")
        # o._bevX/_bevY 是 JS 在障礙物件上自加的內部註記（底線前綴），
        # 不是 payload 欄位，排除後其餘 o.* 必須與編碼欄位全等
        js_obs = {f for f in re.findall(r"\bo\.(\w+)", self.js)
                  if not f.startswith("_")}
        self.assertEqual(obs_encoded, obs_keys)
        self.assertEqual(js_obs, obs_keys,
                         "JS 讀的障礙 o.* 欄位與 Swift ObstacleDTO "
                         "編碼欄位不符")

    def test_road_ahead_dto_freshness_gate(self):
        # 前方車路 DTO 新鮮度全閘：status/statusText/
        # nearestRoadM/accuracyM 與 segments/onRoad/
        # sideRoad/widthSource/nearestWidthM/
        # waitingReason/retryInS/displayRangeM（含
        # bev.rangeM）同由單一 roadFresh 謂詞把關。
        # 舊法只閘後半組，過期膠囊殘留舊宣稱。新增
        # DTO 欄位未閘（或未同步本清單）即紅。
        block = function_block(self.bridge_swift,
                               "func webPayload()")
        m = re.search(r"let roadFresh = (.*?)\n        let roadStatus",
                      block, re.S)
        self.assertIsNotNone(m, "webPayload 缺 roadFresh 謂詞")
        predicate = m.group(1)
        for needle in ("isRunning", 'status != "off"',
                       "updatedUptime", "freshnessWindowS"):
            self.assertIn(needle, predicate,
                          "roadFresh 謂詞缺 %s" % needle)
        # 過期/關閉替代值：偵測中過期改 waiting＋過期
        # 文案（膠囊可見的誠實降級），未偵測/關閉改
        # off＋關閉文案，不沿用舊 status/statusText。
        for needle in ('"waiting"', '"off"',
                       "資料過期", "前方車路：關閉",
                       "let roadStatus = roadFresh",
                       "let roadStatusText = roadFresh"):
            self.assertIn(needle, block,
                          "過期替代邏輯缺 %s" % needle)
        self.assertIn("rangeM: roadFresh", block,
                      "bev.rangeM 未以 roadFresh 把關")
        # DTO 每欄賦值段必須含 roadFresh/roadStatus
        start = block.index("roadAhead: .init(")
        end = block.index("sideWalls:", start)
        dto = block[start:end]
        fields = [(mm.start(), mm.group(1)) for mm in
                  re.finditer(r"^                (\w+):",
                              dto, re.M)]
        self.assertEqual(
            [name for _pos, name in fields],
            ["status", "displayRangeM", "nearestRoadM",
             "onRoad", "sideRoad", "accuracyM",
             "displayNearestM", "uncertaintyM",
             "distanceKind", "sideDirection", "sideShallow",
             "widthSource", "nearestWidthM",
             "waitingReason", "retryInS",
             "authorizationIssue", "statusText",
             "segments"],
            "roadAhead DTO 欄位清單漂移：新增欄位須同步"
            "新鮮度全閘與本測試")
        for i, (pos, name) in enumerate(fields):
            seg_end = fields[i + 1][0] \
                if i + 1 < len(fields) else len(dto)
            segment = dto[pos:seg_end]
            self.assertTrue(
                "roadFresh" in segment
                or "roadStatus" in segment
                or "roadDisplay" in segment,
                "roadAhead DTO 欄位 %s 未以 roadFresh/"
                "roadStatus 把關（過期殘留舊宣稱）" % name)
        # JS 側：waiting 膠囊在 rangeM=6 時可見，過期
        # 降級文案才看得到，不被 rangeM>6 擋住。
        visible = function_block(
            self.js, "function roadStatusVisible(")
        self.assertIn('"waiting"', visible,
                      "JS roadStatusVisible 未含 waiting，"
                      "過期降級膠囊不可見")

    def test_road_ahead_js_semantic_validation(self):
        # 第24項後半 JS 側：status 白名單/statusText 型別/
        # 新鮮度欄位一致性。白名單須與 Swift 狀態集合、
        # WaitingReason、WidthSource rawValue 全等，任一邊
        # 新增值未同步即紅（未知值在 JS 會整層降級揭露，
        # 不可默默畫未驗證語意）。
        road_swift = (ROOT / "Sources" / "RoadAhead.swift").read_text(
            encoding="utf-8")

        def js_array(name):
            m = re.search(r"var %s = \[(.*?)\];" % name,
                          self.js, re.S)
            self.assertIsNotNone(m, "bridge.js 缺 %s 白名單" % name)
            return set(re.findall(r'"([^"]+)"', m.group(1)))

        m = re.search(r"// (off/waiting/[^\n]*)\n\s*// ([^\n]*)",
                      road_swift)
        self.assertIsNotNone(m, "RoadAhead.State 狀態集合註解找不到")
        swift_statuses = set(
            (m.group(1) + m.group(2)).strip().split("/"))
        self.assertEqual(js_array("ROAD_STATUSES"), swift_statuses,
                         "JS status 白名單與 Swift 狀態集合不符")
        self.assertGreaterEqual(len(swift_statuses), 9)
        m = re.search(r"enum WaitingReason[^\{]*\{\s*case ([^\n]+)",
                      road_swift)
        self.assertIsNotNone(m, "WaitingReason enum 找不到")
        self.assertEqual(
            js_array("ROAD_WAITING_REASONS"),
            {c.strip() for c in m.group(1).split(",")},
            "JS waitingReason 白名單與 Swift WaitingReason 不符")
        block = function_block(road_swift, "enum WidthSource")
        swift_width = set()
        for mm in re.finditer(
                r"case (?:`?(\w+)`?)(?: = \"([^\"]+)\")?", block):
            swift_width.add(mm.group(2) or mm.group(1))
        self.assertEqual(js_array("ROAD_WIDTH_SOURCES"), swift_width,
                         "JS widthSource 白名單與 Swift WidthSource 不符")
        # validatePayload 必須走 sanitizeRoadAhead 一致降級，
        # 不可退回無聲 p.roadAhead = null；降級須同步封頂
        # bev.rangeM，缺 DTO 但 bev 延伸 10m 亦降級揭露。
        for needle in ("sanitizeRoadAhead(p.roadAhead, bevRangeV)",
                       "degradedRoadAhead()",
                       "p.bev.rangeM = p.roadAhead.displayRangeM"):
            self.assertIn(needle, self.validate,
                          "validatePayload 缺 %s" % needle)
        self.assertNotIn("p.roadAhead = null", self.validate,
                         "車路畸形無聲 null：膠囊消失不揭露降級")
        degraded = function_block(self.js, "function degradedRoadAhead()")
        for needle in ('status: "waiting"', "displayRangeM: 6",
                       "segments: []", "資料過期或不一致",
                       "未提示不代表無路口"):
            self.assertIn(needle, degraded,
                          "一致降級 DTO 缺 %s" % needle)

    def test_road_ahead_sanitize_behavior(self):
        # 行為測試：抽 sanitizeRoadAhead 等純函式在 node
        # 執行，合法原生組合原樣放行，型別/語意/新鮮度
        # 不一致整層降級 waiting＋過期文案、段/距離清空。
        node = require_node(self)
        parts = [
            "function clamp(v, lo, hi) "
            "{ return Math.min(hi, Math.max(lo, v)); }",
            "function isNum(v) { return typeof v === 'number' "
            "&& isFinite(v); }",
            "function isBool(v) { return typeof v === 'boolean'; }",
            "function isStr(v) { return typeof v === 'string'; }",
            js_function(self.js, "function sanitizeRoadSegments(segments)"),
        ]
        for name in ("ROAD_STATUSES", "ROAD_WAITING_REASONS",
                     "ROAD_AUTHORIZATION_ISSUES",
                     "ROAD_DISTANCE_KINDS",
                     "ROAD_SIDE_DIRECTIONS",
                     "ROAD_WIDTH_SOURCES"):
            m = re.search(r"var %s = \[.*?\];" % name, self.js, re.S)
            self.assertIsNotNone(m, "bridge.js 缺 %s" % name)
            parts.append(m.group(0))
        for anchor in ("function roadIncompleteSuffix(text)",
                       "function roadTextDistanceM(text)",
                       "function roadSegmentMinDistM(poly)"):
            parts.append(js_function(self.js, anchor))
        parts.append(js_function(self.js, "function degradedRoadAhead()"))
        parts.append(js_function(
            self.js, "function sanitizeRoadAhead(ra, bevRangeM)"))
        parts.append(r"""
var seg = [[-1,2],[1,2],[1,8],[-1,8]];
function base(o) {
  var r = {status:"ok", displayRangeM:10, nearestRoadM:5,
    onRoad:false, sideRoad:false, accuracyM:3,
    widthSource:"width", nearestWidthM:7, waitingReason:null,
    retryInS:null, statusText:"前方入路約 5 公尺",
    segments:[seg]};
  Object.assign(r, o || {}); return r;
}
var cleared = {displayRangeM:6, nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[]};
function withCleared(o) {
  return base(Object.assign({}, cleared, o));
}
var cases = [
  ["ok", base(), 10, "ok"],
  ["onRoad", base({status:"onRoad", onRoad:true,
    nearestRoadM:0, statusText:"已在車道上"}), 10, "onRoad"],
  ["off", withCleared({status:"off", accuracyM:null,
    statusText:"前方車路：關閉"}), 6, "off"],
  ["waiting", withCleared({status:"waiting",
    waitingReason:"querying", retryInS:5,
    statusText:"前方車路：地圖查詢中"}), 6, "waiting"],
  ["noRoadHold", base({status:"noRoad", nearestRoadM:null,
    widthSource:null, nearestWidthM:null, segments:[],
    statusText:"前方車路：未提示不代表無路口"}), 10, "noRoad"],
  ["poorGPSOnRoad", withCleared({status:"poorGPS",
    onRoad:true, statusText:"誤差大"}), 6, "poorGPS"],
  ["unknownStatus", base({status:"banana"}), 10, "degraded"],
  ["statusTextType", base({statusText:42}), 10, "degraded"],
  ["statusTextLong", base({statusText:"x".repeat(101)}),
    10, "degraded"],
  ["waitingWithSeg", withCleared({status:"waiting",
    segments:[seg], statusText:"等待"}), 6, "degraded"],
  ["waitingExtended", base({status:"waiting",
    nearestRoadM:null, widthSource:null, nearestWidthM:null,
    segments:[], statusText:"等待"}), 10, "degraded"],
  ["offResidue", withCleared({status:"off", nearestRoadM:5,
    accuracyM:null, statusText:"關閉"}), 6, "degraded"],
  ["bevMismatch", base(), 6, "degraded"],
  ["onRoadFlagFalse", base({status:"onRoad", onRoad:false,
    nearestRoadM:0}), 10, "degraded"],
  ["waitingReasonOnOk", base({waitingReason:"querying"}),
    10, "degraded"],
  ["widthNoSource", base({widthSource:null}), 10, "degraded"],
  ["nearestType", base({nearestRoadM:"5"}), 10, "degraded"],
  ["segDisplay6", base({displayRangeM:6}), 6, "degraded"]
];
var fail = 0;
cases.forEach(function (c) {
  var out = sanitizeRoadAhead(
    JSON.parse(JSON.stringify(c[1])), c[2]);
  var ok = c[3] === "degraded"
    ? out.status === "waiting" &&
      out.statusText.indexOf("過期") >= 0 &&
      out.displayRangeM === 6 && out.segments.length === 0 &&
      out.nearestRoadM === null && out.onRoad === false
    : out.status === c[3];
  if (!ok) { fail++; console.log("FAIL", c[0],
    JSON.stringify(out)); }
});
console.log(fail ? "FAILURES " + fail
  : "ALL PASS " + cases.length);
process.exit(fail ? 1 : 0);
""")
        proc = subprocess.run(
            [node, "-e", "\n".join(parts)],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(
            proc.returncode, 0,
            "sanitizeRoadAhead 行為測試失敗：\n%s%s"
            % (proc.stdout, proc.stderr))
        self.assertIn("ALL PASS", proc.stdout)

    def test_level_and_color_contract(self):
        # Swift levelName：case .x: return "y"；JS rawByLevel + validate 清單
        level_block = function_block(self.bridge_swift, "func levelName(")
        swift_levels = set(re.findall(r'return "(\w+)"', level_block))
        m = re.search(r"var rawByLevel = \{([^}]*)\}", self.validate)
        self.assertIsNotNone(m, "validatePayload 找不到 rawByLevel")
        js_raw = {k: int(v) for k, v in
                  re.findall(r"(\w+): (\d+)", m.group(1))}
        self.assertEqual(js_raw, EXPECTED_LEVEL_RAW)
        self.assertEqual(swift_levels, set(EXPECTED_LEVEL_RAW),
                         "Swift levelName 產出的 level 與 JS rawByLevel 不符")
        validate_levels = set(re.findall(
            r'\["notReady"[^\]]*\]\.indexOf\(p\.level\)', self.validate)
            and re.findall(r'"(\w+)"', re.search(
                r'(\["notReady"[^\]]*\])\.indexOf\(p\.level\)',
                self.validate).group(1)))
        self.assertEqual(validate_levels, set(EXPECTED_LEVEL_RAW))

        # 障礙顏色：Swift color()（default = clear 綠）== JS colorByLevel，
        # 且 validate 的障礙 level 清單 == colorByLevel 鍵
        color_block = function_block(self.bridge_swift, "func color(")
        swift_colors = dict(re.findall(
            r'case \.(\w+):\s*\n?\s*return "(#[0-9a-f]+)"', color_block))
        default = re.search(r'default:\s*\n?\s*return "(#[0-9a-f]+)"',
                            color_block)
        self.assertIsNotNone(default, "Swift color() 找不到 default 顏色")
        swift_colors["clear"] = default.group(1)
        m = re.search(r"var colorByLevel = \{([^}]*)\}", self.validate)
        self.assertIsNotNone(m, "validatePayload 找不到 colorByLevel")
        js_colors = dict(re.findall(r'(\w+): "(#[0-9a-f]+)"', m.group(1)))
        self.assertEqual(js_colors, swift_colors,
                         "障礙顏色 JS colorByLevel 與 Swift color() 不符"
                         "（顏色與等級不一致會整包被 validate 打回）")
        obs_levels = set(re.findall(r'"(\w+)"', re.search(
            r'(\["clear"[^\]]*\])\.indexOf\(o\.level\)',
            self.validate).group(1)))
        self.assertEqual(obs_levels, set(js_colors))

    # ---------------------------------------------------------- 抽取器自測

    def test_extractor_js_types_ignores_comments(self):
        sample = strip_js_comments(
            '/* send({ type: "evil" }); */\n'
            '// send({ type: "evil2" });\n'
            'send({ type: running ? "start" : "stop" });\n'
            'var msg = { type: "ack", seq: 1 }; send(msg);\n'
            'var re = /[&<>\\"\']/g; send({ type: "ready" });\n')
        types, tokens = js_sent_types(sample)
        self.assertEqual(types, {"start", "stop", "ack", "ready"})
        self.assertEqual(tokens, 3)

    def test_extractor_dom_ids_and_setting_rows(self):
        sample = strip_js_comments(
            'var settingEls = [\n'
            '  ["heightNum", "phoneHeightM", "num"],\n'
            '  ["soundToggle", "soundOn", "bool"]\n'
            '];\n'
            '$("bev"); shown("fovSlider", 60); /* $("ghost") */\n')
        rows = js_setting_rows(sample)
        self.assertEqual(rows, [("heightNum", "phoneHeightM", "num"),
                                ("soundToggle", "soundOn", "bool")])
        self.assertEqual(js_dom_ids(sample, rows),
                         {"bev", "fovSlider", "heightNum", "soundToggle"})

    def test_extractor_swift_sets(self):
        sample = ('private static let knownTypes: Set<String> = [\n'
                  '    "ready", "ack",\n]\n'
                  '/// 文件範例 case "evil": 不可誤入\n')
        self.assertEqual(swift_string_set(sample, "knownTypes"),
                         {"ready", "ack"})


# ---------------------------------------------------- 第27項後半
# DTO 欄位型別/nullability、bridge 驗證行為（node 實跑
# validatePayload，非 needle）、PiP state 契約。舊覆蓋只到
# 頂層/BEV/Obstacle 欄位集合與 PiP 預設關：巢狀 DTO
# （SideWall(s)/RoadAhead）型別漂移、合成 Encodable 省略
# nil key 與明確 null 的差異、validatePayload 本體被掏空、
# PiP arm/disarm/事件狀態機改壞，全都測不到。

PIP_SWIFT = ROOT / "Sources" / "PiPController.swift"
ENGINE_SWIFT = ROOT / "Sources" / "WarningEngine.swift"


def swift_struct_fields(swift, anchor, indent):
    """struct 本體內指定縮排的 var 欄位 {name: (type, default)}。
    先剔註解，註解裡的 var 範例不誤入。"""
    code = static_checks._strip_code_comments(swift)
    block = function_block(code, anchor)
    fields = {}
    for name, typ, default in re.findall(
            r"^ {%d}var (\w+): (.+?)(?: = (.+))?$"
            % indent, block, re.M):
        fields[name] = (typ.strip(),
                        default.strip() if default else None)
    return fields


def swift_enum_cases(swift, anchor):
    """enum case {name: associated_type_or_None}（剔註解後）。"""
    code = static_checks._strip_code_comments(swift)
    block = function_block(code, anchor)
    cases = {}
    for line in re.findall(r"^\s*case ([^\n]+)$", block, re.M):
        for part in line.split(","):
            m = re.match(r"\s*(\w+)(?:\(([^)]*)\))?\s*$", part)
            if m:
                cases[m.group(1)] = m.group(2)
    return cases


class DtoFieldContractTest(unittest.TestCase):
    """巢狀 DTO 欄位/型別/nullability 定版表。改型別、
    改 Optional、加欄未同步 JS/validate 即紅。"""

    @classmethod
    def setUpClass(cls):
        cls.bridge_swift = WEB_BRIDGE_SWIFT.read_text(
            encoding="utf-8")
        cls.js = strip_js_comments(
            BRIDGE_JS.read_text(encoding="utf-8"))

    def test_nested_dto_field_types(self):
        expected = {
            "struct BEV: Encodable": {
                "rangeM": "Double", "corridorHalfM": "Double",
                "hfovDeg": "Double", "blindZoneM": "Double",
                "gateReady": "Bool",
                "visiblePolygon": "[[Double]]?",
                "coverageReady": "Bool",
                "maxCoveredM": "Double"},
            "struct SideWallDTO: Encodable": {
                "hasWall": "Bool", "distanceM": "Double?",
                "confidence": "Double"},
            "struct SideWallsDTO: Encodable": {
                "left": "SideWallDTO", "right": "SideWallDTO",
                "attitudeStatus": "String",
                "imuDelayMs": "Int?"},
            "struct RoadAheadDTO: Encodable": {
                "status": "String", "displayRangeM": "Double",
                "nearestRoadM": "Double?", "onRoad": "Bool",
                "sideRoad": "Bool", "accuracyM": "Double?",
                "displayNearestM": "Double?",
                "uncertaintyM": "Double?",
                "distanceKind": "String?",
                "sideDirection": "String?",
                "sideShallow": "Bool?",
                "widthSource": "String?",
                "nearestWidthM": "Double?",
                "waitingReason": "String?",
                "retryInS": "Int?",
                "authorizationIssue": "String?",
                "statusText": "String",
                "segments": "[[[Double]]]",
                "attribution": "String"},
            "struct ObstacleDTO: Encodable": {
                "id": "String", "label": "String",
                "superClass": "String", "dist": "Double?",
                "lat": "Double?", "bearing": "Double",
                "widthM": "Double?", "heightM": "Double?",
                "safetyHalfWidthM": "Double?",
                "widthTruncated": "Bool?", "level": "String",
                "levelRaw": "Int", "inCorridor": "Bool",
                "tooClose": "Bool", "depthUnknown": "Bool",
                "distText": "String", "distRangeText": "String",
                "ttcText": "String", "srcText": "String",
                "color": "String"},
        }
        for anchor, want in expected.items():
            got = {k: v[0] for k, v in swift_struct_fields(
                self.bridge_swift, anchor, 8).items()}
            self.assertEqual(got, want, anchor)

    def test_top_level_nullability_partition(self):
        fields = swift_struct_fields(
            self.bridge_swift, "struct WebUIPayload: Encodable", 4)
        self.assertGreaterEqual(len(fields), 45)
        optionals = {k for k, (t, _d) in fields.items()
                     if t.endswith("?")}
        # Optional 頂層欄位 = 明確 null 語意（未知/無目標）；
        # 新增 Optional 必須同步 JS validate 的 null 放行。
        self.assertEqual(optionals, {
            "warnTargetId", "nearestId", "depthFresh",
            "depthAgeMs", "depthBackend", "walkSpeedMps",
            "dangerTtcSeconds", "cautionTtcSeconds", "depthFps",
            "cpuPercent", "gpuPercent", "memoryMB",
            "thermalState"})
        for name, typ in [("settings", "Settings"),
                          ("bev", "BEV"),
                          ("obstacles", "[ObstacleDTO]"),
                          ("roadAhead", "RoadAheadDTO"),
                          ("sideWalls", "SideWallsDTO")]:
            self.assertEqual(fields[name][0], typ, name)

    def test_encode_null_semantics(self):
        # 自訂 encode 的 DTO：Optional 以 c.encode 輸出明確
        # null；encodeIfPresent 會省略 key，JS 的 "x" in p
        # 分流（缺欄=舊殼、null=未知）即被破壞，全檔禁用。
        self.assertNotIn("encodeIfPresent", self.bridge_swift)
        for ext in ("WebUIPayload", "WebUIPayload.BEV",
                    "WebUIPayload.ObstacleDTO"):
            block = function_block(
                self.bridge_swift, "extension %s {" % ext)
            keys, encoded = swift_coding_keys(
                self.bridge_swift, ext)
            self.assertEqual(encoded, keys, ext)
            for key in keys:
                self.assertEqual(
                    len(re.findall(r"forKey:\s*\.%s\b" % key,
                                   block)), 1,
                    "%s.%s encode 次數應恰一次" % (ext, key))
        # 合成 Encodable 的 DTO：nil Optional 省略 key（非
        # null）。若日後加自訂 encode/CodingKeys，JS validate
        # 的缺欄放行前提改變，必須同步改本測試與 validate。
        for name in ("SideWallDTO", "SideWallsDTO",
                     "RoadAheadDTO", "Settings"):
            self.assertNotIn(
                "extension WebUIPayload.%s" % name,
                self.bridge_swift,
                "%s 出現自訂 encode extension，nil 省略 "
                "key 語意改變" % name)

    def test_js_nested_reads_within_dto(self):
        road = set(swift_struct_fields(
            self.bridge_swift,
            "struct RoadAheadDTO: Encodable", 8))
        js_road = set(re.findall(r"\b(?:ra|raV)\.(\w+)", self.js))
        self.assertLessEqual(js_road, road,
                             "JS 讀了 RoadAheadDTO 不存在欄位")
        # DTO 每欄 JS 都必須讀（sanitizeRoadAhead 全欄
        # 驗證）；新增欄位 JS 不讀即紅，不可默默送了沒人用。
        self.assertEqual(road - js_road, set())
        walls = set(swift_struct_fields(
            self.bridge_swift,
            "struct SideWallsDTO: Encodable", 8))
        js_walls = set(re.findall(r"\bsw\.(\w+)", self.js))
        # left/right 以 cfg[0] 動態存取，另驗字面量存在
        self.assertIn('["left", -1,', self.js)
        self.assertIn('["right", 1,', self.js)
        self.assertEqual(js_walls | {"left", "right"}, walls)
        wall = set(swift_struct_fields(
            self.bridge_swift,
            "struct SideWallDTO: Encodable", 8))
        self.assertEqual(
            set(re.findall(r"\bsd\.(\w+)", self.js)), wall)


def _valid_payload():
    return {
        "v": 1, "seq": 1, "gen": 1, "tsMs": 1700000000000,
        "stateAgeMs": 0, "level": "clear", "levelRaw": 2,
        "bannerText": "前方暢通", "gateReady": True,
        "isRunning": True, "cameraReady": True,
        "modeLabel": "偵測中", "nearestArrow": "",
        "nearestTitle": "無障礙", "nearestDistance": "",
        "nearestSub": "", "tiltDeg": 70, "rollDeg": 0,
        "tiltValid": True, "blindZoneM": 1, "hfovDeg": 60,
        "fps": 30, "detectorReady": True, "depthReady": True,
        "gyroReady": True, "soundReady": True,
        "vibrationReady": True, "muted": False,
        "muteRemaining": 0, "settingsOpen": False,
        "warnTargetId": None, "nearestId": None,
        "depthFresh": True, "depthAgeMs": 100,
        "wakeLockHeld": True, "geometryCalibrated": False,
        "depthScaleCalibrated": False,
        "depthBackend": "YOLO26n-depth", "walkSpeedMps": None,
        "dangerTtcSeconds": 2.5, "cautionTtcSeconds": 4.0,
        "walkSpeedSource": "setting",
        "effectiveWalkSpeedMps": 1.4,
        "settings": {"phoneHeightM": 1.2, "longEdgeFovDeg": 60,
                     "depthScale": 1, "walkSpeed": 1.4,
                     "previewOn": True, "soundOn": True,
                     "vibrationOn": True, "depthOn": True},
        "bev": {"rangeM": 10, "corridorHalfM": 0.3,
                "hfovDeg": 60, "blindZoneM": 1,
                "gateReady": True,
                "visiblePolygon": [[-1, 1], [1, 1], [1, 6],
                                   [-1, 6]]},
        "obstacles": [{
            "id": "o1", "label": "人", "superClass": "person",
            "dist": 3, "lat": 0, "bearing": 0, "widthM": 0.5,
            "heightM": None, "safetyHalfWidthM": 0.3,
            "widthTruncated": False, "level": "clear",
            "levelRaw": 2, "inCorridor": True,
            "tooClose": False, "depthUnknown": False,
            "distText": "3.0m", "distRangeText": "",
            "ttcText": "", "srcText": "", "color": "#2ee66b"}],
        "sideWalls": {
            "left": {"hasWall": True, "distanceM": 2,
                     "confidence": 0.9},
            "right": {"hasWall": False, "distanceM": None,
                      "confidence": 0},
            "attitudeStatus": "corrected", "imuDelayMs": 10},
        "roadAhead": {
            "status": "ok", "displayRangeM": 10,
            "nearestRoadM": 3, "onRoad": False,
            "sideRoad": False, "accuracyM": 5,
            "widthSource": "lanes", "nearestWidthM": 7,
            "waitingReason": None, "retryInS": None,
            "authorizationIssue": None,
            "statusText": "前方 3 公尺有車路",
            "segments": [[[-1, 2], [1, 2], [1, 5], [-1, 5]]],
            "attribution": "© OpenStreetMap contributors"},
    }


class BridgeValidationBehaviorTest(unittest.TestCase):
    """node 實跑 bridge.js 的 validatePayload（抽真函式，
    非複刻邏輯）：驗證本體被掏空/放寬/收緊到誤殺合法
    快照，皆紅。node 缺席 skip，不假裝通過。"""

    def _run_cases(self, cases):
        node = require_node(self)
        js = strip_js_comments(
            BRIDGE_JS.read_text(encoding="utf-8"))
        # 依賴閉包抽取：自 validatePayload 起，遞迴抽它
        # 呼叫且 bridge.js 有定義的函式（sanitizeRoadAhead/
        # sanitizeRoadSegments/isNum/clamp…），改版新增
        # helper 不會讓 harness 因缺函式假紅、也不複刻邏輯。
        extracted = {}
        queue = ["validatePayload"]
        while queue:
            name = queue.pop()
            if name in extracted:
                continue
            m = re.search(r"function %s\([^)]*\)" % name, js)
            self.assertIsNotNone(m, "找不到函式 %s" % name)
            anchor = m.group(0)
            body = anchor + function_block(js, anchor)
            extracted[name] = body
            for callee in re.findall(r"\b(\w+)\s*\(", body):
                if callee not in extracted and re.search(
                        r"function %s\(" % callee, js):
                    queue.append(callee)
        self.assertGreaterEqual(len(extracted), 5)
        # 被抽函式引用的模組常數（ROAD_STATUSES 等）一併抽
        consts = []
        joined = "\n".join(extracted.values())
        for name in sorted(set(re.findall(
                r"\b([A-Z][A-Z0-9_]{2,})\b", joined))):
            m = re.search(r"var %s = [^;]+;" % name, js)
            if m:
                consts.append(m.group(0))
        parts = (["var lastSeq = 0;"] + consts
                 + list(extracted.values()))
        parts.append(
            "var input = JSON.parse(require('fs')"
            ".readFileSync(0, 'utf8'));"
            "var out = input.map(function (p) {"
            "  lastSeq = 0;"
            "  var valid = validatePayload(p);"
            "  return {valid: valid,"
            "    roadStatus: (p && p.roadAhead)"
            "      ? p.roadAhead.status : null,"
            "    depthBackend: (p && 'depthBackend' in p)"
            "      ? p.depthBackend : null,"
            "    superClass: (p && p.obstacles &&"
            "      p.obstacles[0]) ? p.obstacles[0].superClass"
            "      : null,"
            "    authorizationIssue: (p && p.roadAhead)"
            "      ? (p.roadAhead.authorizationIssue ?? null)"
            "      : null,"
            "    segments: (p && p.roadAhead &&"
            "      Array.isArray(p.roadAhead.segments))"
            "      ? p.roadAhead.segments.length : null};"
            "});"
            "process.stdout.write(JSON.stringify(out));")
        proc = subprocess.run(
            [node, "-e", "\n".join(parts)],
            input=json.dumps([c[1] for c in cases]),
            capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0,
                         "node harness 失敗：%s" % proc.stderr)
        return json.loads(proc.stdout)

    def test_validate_payload_behavior(self):
        base = _valid_payload()

        def mut(fn):
            p = copy.deepcopy(base)
            fn(p)
            return p

        # (名稱, payload, 期望 valid, 期望 roadAhead.status
        #  （畸形降級為 waiting 過期組）或 None=不查,
        #  期望 segments 長或 None)
        cases = [
            ("valid_full", base, True, "ok", 1),
            # 合成 Encodable：nil Optional 省略 key 必須放行
            ("synthesized_optionals_omitted", mut(lambda p: (
                [p["roadAhead"].pop(k) for k in (
                    "nearestRoadM", "accuracyM", "widthSource",
                    "nearestWidthM", "waitingReason",
                    "retryInS", "authorizationIssue")],
                p["sideWalls"]["right"].pop("distanceM"),
                p["sideWalls"].pop("imuDelayMs"))),
             True, "ok", 1),
            # 舊殼缺新欄：降級顯示，不整包打回
            ("old_shell_missing_optionals", mut(lambda p: (
                [p.pop(k) for k in (
                    "gen", "modeLabel", "wakeLockHeld",
                    "geometryCalibrated", "depthScaleCalibrated",
                    "depthBackend", "walkSpeedMps",
                    "walkSpeedSource", "effectiveWalkSpeedMps",
                    "warnTargetId", "nearestId", "depthFresh",
                    "depthAgeMs", "roadAhead", "sideWalls")],
                p["bev"].pop("visiblePolygon"),
                [p["obstacles"][0].pop(k) for k in (
                    "heightM", "safetyHalfWidthM",
                    "widthTruncated")])),
             True, None, None),
            ("seq_replay", mut(lambda p: p.update(seq=0)),
             False, None, None),
            ("schema_v2", mut(lambda p: p.update(v=2)),
             False, None, None),
            ("level_raw_mismatch", mut(lambda p: p.update(
                level="danger")), False, None, None),
            ("level_unknown", mut(lambda p: p.update(
                level="safe", levelRaw=2)), False, None, None),
            ("banner_empty", mut(lambda p: p.update(
                bannerText="")), False, None, None),
            ("gen_negative", mut(lambda p: p.update(gen=-1)),
             False, None, None),
            ("gen_fraction", mut(lambda p: p.update(gen=1.5)),
             False, None, None),
            ("depth_age_negative", mut(lambda p: p.update(
                depthAgeMs=-1)), False, None, None),
            ("warn_target_empty", mut(lambda p: p.update(
                warnTargetId="")), False, None, None),
            ("walk_speed_out", mut(lambda p: p.update(
                walkSpeedMps=7)), False, None, None),
            ("effective_walk_speed_out", mut(lambda p: p.update(
                effectiveWalkSpeedMps=3)), False, None, None),
            ("bev_hfov_drift", mut(lambda p: p["bev"].update(
                hfovDeg=61)), False, None, None),
            ("bev_gate_mismatch", mut(lambda p: p["bev"].update(
                gateReady=False)), False, None, None),
            ("visible_polygon_too_few", mut(lambda p: p["bev"]
                .update(visiblePolygon=[[0, 1], [1, 1]])),
             False, None, None),
            ("settings_out_of_range", mut(lambda p: p["settings"]
                .update(phoneHeightM=2)), False, None, None),
            ("danger_obstacle_green", mut(lambda p: p[
                "obstacles"][0].update(level="danger",
                                       levelRaw=4)),
             False, None, None),
            ("duplicate_obstacle_id", mut(lambda p: p[
                "obstacles"].append(
                    dict(p["obstacles"][0]))),
             False, None, None),
            ("proto_obstacle_id_ok", mut(lambda p: p[
                "obstacles"][0].update(id="__proto__")),
             True, "ok", 1),
            ("obstacle_dist_negative", mut(lambda p: p[
                "obstacles"][0].update(dist=-1)),
             False, None, None),
            ("obstacle_width_too_small", mut(lambda p: p[
                "obstacles"][0].update(widthM=0.01)),
             False, None, None),
            ("width_truncated_nonbool", mut(lambda p: p[
                "obstacles"][0].update(widthTruncated="yes")),
             False, None, None),
            ("safety_halfwidth_out", mut(lambda p: p[
                "obstacles"][0].update(safetyHalfWidthM=7)),
             False, None, None),
            ("sidewall_haswall_no_distance", mut(lambda p: p[
                "sideWalls"]["left"].update(distanceM=None)),
             False, None, None),
            ("sidewall_confidence_out", mut(lambda p: p[
                "sideWalls"]["left"].update(confidence=2)),
             False, None, None),
            ("imu_delay_negative", mut(lambda p: p[
                "sideWalls"].update(imuDelayMs=-1)),
             False, None, None),
            ("attitude_status_nonstring", mut(lambda p: p[
                "sideWalls"].update(attitudeStatus=3)),
             False, None, None),
            # display-only 車路畸形只降級該層，不整包 stale
            # （與 sideWalls 畸形整包拒絕的不對稱是定版行為）
            ("road_bad_range_downgrades", mut(lambda p: p[
                "roadAhead"].update(displayRangeM=7)),
             True, "waiting", 0),
            ("road_segments_not_array_downgrades",
             mut(lambda p: p["roadAhead"].update(
                 segments="x")), True, "waiting", 0),
            ("road_retry_fraction_downgrades", mut(lambda p: p[
                "roadAhead"].update(retryInS=1.5)),
             True, "waiting", 0),
            ("road_width_out_downgrades", mut(lambda p: p[
                "roadAhead"].update(nearestWidthM=61)),
             True, "waiting", 0),
            ("road_degenerate_segment_isolated", mut(
                lambda p: p["roadAhead"].update(segments=[
                    [[-1, 2], [1, 2], [1, 5], [-1, 5]],
                    [[0, 0], [0, 0], [0, 0]]])),
             True, "ok", 1),
            # Q2 第9項：display-only 未知枚舉欄位級降級，
            # 不整層 waiting（authorizationIssue 清 null，
            # status/段保留）
            ("road_authorization_unknown_field_downgrade",
             mut(lambda p: p["roadAhead"].update(
                 authorizationIssue="bogus")),
             True, "ok", 1),
            # Q2 第8項：depthBackend 畸形 sentinel，不整包
            # stale；未知名稱放行（不白名單）
            ("depth_backend_nonstring_sentinel",
             mut(lambda p: p.update(depthBackend=123)),
             True, "ok", 1),
            ("depth_backend_empty_sentinel",
             mut(lambda p: p.update(depthBackend="")),
             True, "ok", 1),
            ("depth_backend_long_sentinel",
             mut(lambda p: p.update(depthBackend="x" * 65)),
             True, "ok", 1),
            ("depth_backend_unknown_name_ok",
             mut(lambda p: p.update(
                 depthBackend="FutureDepthV9")),
             True, "ok", 1),
            ("depth_backend_missing_ok",
             mut(lambda p: p.pop("depthBackend")),
             True, "ok", 1),
            # Q2 第9項：superClass 未知→unknown，不整包
            ("superclass_unknown_downgrade",
             mut(lambda p: p["obstacles"][0].update(
                 superClass="bicycle")),
             True, "ok", 1),
            ("superclass_nonstring_downgrade",
             mut(lambda p: p["obstacles"][0].update(
                 superClass=7)),
             True, "ok", 1),
            ("ttc_seconds_out", mut(lambda p: p.update(
                dangerTtcSeconds=11)), False, None, None),
        ]
        results = self._run_cases(cases)
        self.assertEqual(len(results), len(cases))
        for (name, _p, want_valid, want_road_status,
             want_segments), got in zip(cases, results):
            self.assertEqual(got["valid"], want_valid, name)
            if want_road_status is not None:
                self.assertEqual(got["roadStatus"],
                                 want_road_status, name)
            if want_segments is not None:
                self.assertEqual(got["segments"],
                                 want_segments, name)
        by_name = {c[0]: r for c, r in zip(cases, results)}
        for name in ("depth_backend_nonstring_sentinel",
                     "depth_backend_empty_sentinel",
                     "depth_backend_long_sentinel"):
            self.assertEqual(by_name[name]["depthBackend"],
                             "未知後端（格式異常）", name)
        self.assertEqual(
            by_name["depth_backend_unknown_name_ok"]
            ["depthBackend"], "FutureDepthV9")
        self.assertIsNone(
            by_name["depth_backend_missing_ok"]["depthBackend"])
        for name in ("superclass_unknown_downgrade",
                     "superclass_nonstring_downgrade"):
            self.assertEqual(by_name[name]["superClass"],
                             "unknown", name)
        self.assertIsNone(
            by_name["road_authorization_unknown_field_downgrade"]
            ["authorizationIssue"])



class BridgeRoadSemanticBehaviorTest(unittest.TestCase):
    """第21-32項 JS 行為：sanitize 語意混合式/封頂、平滑
    漂移、strip/路緣切分、標籤 reserve、stale epoch、
    waiting 授權矩陣、DT 膠囊、隱私文案。node 實跑抽出
    的真函式；REQUIRE_NODE=1 缺 node fail。"""

    def _harness(self):
        node = require_node(self)
        js = strip_js_comments(
            BRIDGE_JS.read_text(encoding="utf-8"))
        parts = [
            "function clamp(v, lo, hi) "
            "{ return Math.min(hi, Math.max(lo, v)); }",
            "function isNum(v) { return typeof v === 'number' "
            "&& isFinite(v); }",
            "function isBool(v) { return typeof v === 'boolean'; }",
            "function isStr(v) { return typeof v === 'string'; }",
            "var fakeNow = 0; function monoNow() { return fakeNow; }",
            "var textMeasureCache = Object.create(null);"
            "var textMeasureCacheSize = 0;"
            "var domRectCache = Object.create(null);",
            # Q2 harness 全域：深度圖齡錨點、GL 狀態、
            # drawBev stub（context restored 重繪計數）
            "var depthAnchorSeq = 1, depthAgeAtReceiptMs = 0,"
            " depthReceivedMono = 0;",
            "var gl3d = null, glProg = null, glBuf = null,"
            " gl3dFailed = false, glContextLost = false,"
            " last = null, staleShown = false,"
            " drawBevCalls = 0;"
            "function drawBev(p) { drawBevCalls++; }",
        ]
        m = re.search(r"var HIDDEN_DEGRADED_RE =\s*\n?\s*/[^;]+;",
                      js)
        self.assertIsNotNone(m, "bridge.js 缺 HIDDEN_DEGRADED_RE")
        parts.append(m.group(0))
        for name in ("DETECT_CAP_M", "CORRIDOR_HALF"):
            m = re.search(r"var %s = [0-9.]+;" % name, js)
            self.assertIsNotNone(m, "bridge.js 缺 %s" % name)
            parts.append(m.group(0))
        for name in ("ROAD_STATUSES", "ROAD_WAITING_REASONS",
                     "ROAD_AUTHORIZATION_ISSUES",
                     "ROAD_DISTANCE_KINDS",
                     "ROAD_SIDE_DIRECTIONS",
                     "ROAD_WIDTH_SOURCES", "ROAD_EDGE_GRADES"):
            m = re.search(r"var %s = \[.*?\];" % name, js, re.S)
            self.assertIsNotNone(m, "bridge.js 缺 %s" % name)
            parts.append(m.group(0))
        for anchor in (
                "function clearMeasureCaches()",
                "function measureTextWidth(ctx, text)",
                "function sanitizeRoadSegments(segments)",
                "function roadIncompleteSuffix(text)",
                "function roadTextDistanceM(text)",
                "function roadSegmentMinDistM(poly)",
                "function degradedRoadAhead()",
                "function sanitizeRoadAhead(ra, bevRangeM)",
                "function smoothedRoadNearTextM(nearest, nowMs)",
                "function roadStatusLabel(ra)",
                "function roadStatusHasDegradedTag(text)",
                "function roadStatusDegraded(ra, text)",
                "function roadEdgesOf(clipped, rangeM)",
                "function polygonAreaAbs(poly)",
                "function corridorHalfOf(p)",
                "function depthAgeLiveMs(p)",
                "function depthFreshEffective(p)",
                "function depthBackendName(p)",
                "function depthBackendKind(p)",
                "function calibrationOk(p)",
                "function nativeVisiblePolygon(p)",
                "function hiddenDegradedSegment(seg)",
                "function visibleDegradedText(text)",
                "function degradedReasonItems(p, displayOnly)",
                "function sanitizeDegradedReasons(p)",
                "function roadAttributionText(ra)",
                "function roadLegendRect(ctx, w, h, ra, roadDrawn)",
                "function drawTopLegend(ctx, w, y, lines)",
                "function degradedShortReason(p)",
                "function effectiveBannerText(p, ds)",
                "function shortBannerText(p, ds, landscape)",
                "function effectiveNearestTitle(p, ds)",
                "function effectiveNearestSub(p, ds)",
                "function directionBlockedText(p)",
                "function visibleCoverageOk(vis)",
                "function coverageReadyOf(p, vis)",
                "function clipPolygonToRect(poly, minX, maxX,"
                " minY, maxY)",
                "function visibleRowRuns(vis)",
                "function visibleStripQuads(vis)",
                "function visibleRunRings(vis)",
                "function corridorPolysOf(vis, corridorHalf,"
                " detectM)",
                "function handleGLContextLost(e)",
                "function handleGLContextRestored()",
                "function triangulatePolygon(poly)",
                "function labelRectsOverlap(a, b)",
                "function reserveLabelRect(placed, x, y, w, h, prio)",
                "function placeLabelCenter(placed, cx, cy, tw, th,"
                " w, h,",
                "function createStaleAnnounceGate()",
                "function announceDecision(key, lastKey, recent,",
                "function fitRoadCapsuleText(ctx, w, ra, dt)"):
            parts.append(js_function(js, anchor))
        # smoothed 狀態變數（函式本體外宣告）
        parts.insert(5, "var roadNearShown = null,"
                        " roadNearCandidateDir = 0,"
                        " roadNearCandidateDeadline = 0;")
        return node, parts

    def _run(self, script):
        node, parts = self._harness()
        parts.append(script)
        proc = subprocess.run(
            [node, "-e", "\n".join(parts)],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0,
                         "行為測試失敗：\n%s%s"
                         % (proc.stdout, proc.stderr))
        self.assertIn("ALL PASS", proc.stdout)

    def test_sanitize_semantic_golden_and_fake_safe(self):
        self._run(r"""
var seg = [[-1,2],[1,2],[1,8],[-1,8]];
var farSeg = [[-1,8],[1,8],[1,10],[-1,10]];
var originSeg = [[-1,-0.4],[1,-0.4],[1,4],[-1,4]];
function base(o) {
  var r = {status:"ok", displayRangeM:10, nearestRoadM:5,
    onRoad:false, sideRoad:false, accuracyM:3,
    widthSource:"width", nearestWidthM:7, waitingReason:null,
    retryInS:null, authorizationIssue:null,
    statusText:"前方入路約 5 公尺", segments:[seg]};
  Object.assign(r, o || {}); return r;
}
var cleared = {displayRangeM:6, nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[]};
function wc(o) { return base(Object.assign({}, cleared, o)); }
var fail = 0;
function check(name, cond, out) {
  if (!cond) { fail++; console.log("FAIL", name,
    JSON.stringify(out)); }
}
function san(r, range) {
  return sanitizeRoadAhead(JSON.parse(JSON.stringify(r)),
                           range == null ? r.displayRangeM : range);
}
// 合法金樣本不得誤殺
[5, 6, 7].forEach(function (acc) {
  var out = san(base({accuracyM: acc}));
  check("accuracy" + acc, out.status === "ok", out);
});
[11, 12].forEach(function (n) {
  var out = san(base({nearestRoadM: n, segments: [farSeg],
    statusText: "前方入路約 " + n + " 公尺"}));
  check("nearest" + n, out.status === "ok" &&
        out.nearestRoadM === n, out);
});
var out = san(base({status:"noRoad", nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[],
  statusText:"前方車路：未提示不代表無路口"}));
check("holdNoRoadNoSeg", out.status === "noRoad", out);
out = san(base({status:"sideRoad", sideRoad:true,
  nearestRoadM:null, widthSource:null, nearestWidthM:null,
  segments:[], statusText:"側邊有車路"}));
check("holdSideRoadNoSeg", out.status === "sideRoad", out);
out = san(wc({status:"poorGPS", onRoad:true,
  statusText:"誤差大，可能已在車道上"}));
check("poorGPSOnRoad", out.status === "poorGPS", out);
out = san(wc({status:"waiting", waitingReason:"querying",
  statusText:"前方車路：地圖查詢中·地圖不完整"}));
check("incompleteWaiting", out.status === "waiting" &&
      out.statusText.indexOf("地圖不完整") >= 0, out);
out = san(base({statusText:"前方入路約 5 公尺·地圖不完整"}));
check("incompleteOkSuffix", out.status === "ok", out);
var oldShell = base();
["accuracyM","widthSource","nearestWidthM","onRoad",
 "sideRoad","waitingReason","retryInS","authorizationIssue"]
  .forEach(function (k) { delete oldShell[k]; });
out = san(oldShell);
check("oldShellMissingFields", out.status === "ok", out);
out = san(base({segments: []}));
check("okNoSegmentAllowed", out.status === "ok", out);
// 假安全包
out = san(base({status:"noRoad", nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[],
  statusText:"前方安全，無路口"}));
check("fakeNoRoad", out.status === "noRoad" &&
  out.statusText.indexOf("未提示不代表無路口") >= 0 &&
  out.statusText.indexOf("安全") < 0, out);
out = san(wc({status:"poorGPS",
  statusText:"前方入路約 5 公尺"}));
check("fakePoorGPSPrecise", out.status === "poorGPS" &&
  out.statusText.indexOf("無法定距") >= 0 &&
  out.statusText.indexOf("前方入路約") < 0, out);
out = san(wc({status:"headingUnknown",
  statusText:"前方入路約 5 公尺·地圖不完整"}));
check("fakeHeadingPrecise", out.statusText.indexOf("無法定距") >= 0 &&
  out.statusText.indexOf("地圖不完整") >= 0, out);
out = san(wc({status:"poorGPS",
  statusText:"誤差大，前方入路約 5 公尺區間"}));
check("poorGPSSinglePointRewrittenDespiteTag",
  out.statusText.indexOf("無法定距") >= 0 &&
  out.statusText.indexOf("約 5 公尺") < 0, out);
out = san(base({statusText:"前方入路約 9 公尺"}));
check("textDistMismatch", out.nearestRoadM === null &&
  out.statusText.indexOf("無法定距") >= 0, out);
out = san(base({accuracyM: 8}));
check("accuracy8Degraded", out.status === "waiting" &&
  out.displayRangeM === 6 && out.segments.length === 0, out);
out = san(base({status:"noRoad", accuracyM: 20,
  nearestRoadM:null, widthSource:null, nearestWidthM:null,
  segments:[], statusText:"未提示不代表無路口"}));
check("noRoadAccuracyDegraded", out.status === "waiting", out);
out = san(base({nearestRoadM: 13, segments:[farSeg],
  statusText:"前方入路約 13 公尺"}));
check("nearest13Degraded", out.status === "waiting", out);
out = san(base({nearestRoadM: 2, segments:[farSeg],
  statusText:"前方入路約 2 公尺"}));
check("geometryFarSegDroppedOnly", out.status === "ok" &&
  out.segments.length === 0 &&
  out.statusText.indexOf("2 公尺") >= 0, out);
out = san(base({segments:[originSeg]}));
check("geometryOriginSegDropped", out.status === "ok" &&
  out.segments.length === 0, out);
out = san(base({status:"onRoad", onRoad:true, nearestRoadM:0,
  segments:[originSeg], statusText:"已在車道上"}));
check("onRoadOriginSegKept", out.status === "onRoad" &&
  out.segments.length === 1, out);
// 雙重 validate 冪等
var once = san(base({statusText:"前方入路約 9 公尺"}));
var twice = sanitizeRoadAhead(
  JSON.parse(JSON.stringify(once)), once.displayRangeM);
check("doubleValidateIdempotent",
  twice.status === once.status &&
  twice.statusText === once.statusText, twice);
// 50k 段封頂有界
var many = base({segments: Array.from({length: 50000},
  function () { return seg; })});
var t0 = Date.now();
out = sanitizeRoadAhead(many, 10);
check("segments50kCapped", out.status === "waiting" &&
  out.segments.length === 0 && Date.now() - t0 < 1000, out);
out = san(base({segments: Array.from({length: 129},
  function () { return seg; })}));
check("segments129Degraded", out.status === "waiting", out);
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_smoothing_stale_waiting_auth_dt(self):
        self._run(r"""
var fail = 0;
function check(name, cond, extra) {
  if (!cond) { fail++; console.log("FAIL", name, extra); }
}
// 平滑漂移：同方向續移不重置、到期採最新
check("smoothInit", smoothedRoadNearTextM(6, 0) === 6);
check("smoothApproachHold", smoothedRoadNearTextM(5.5, 0) === 6);
check("smoothApproachDrift", smoothedRoadNearTextM(5.2, 200) === 6);
check("smoothApproachAdoptLatest",
      smoothedRoadNearTextM(5.0, 260) === 5.0);
roadNearShown = null; roadNearCandidateDir = 0;
check("smoothRecedeInit", smoothedRoadNearTextM(4, 0) === 4);
check("smoothRecedeHold", smoothedRoadNearTextM(4.5, 0) === 4);
check("smoothRecedeDrift", smoothedRoadNearTextM(4.8, 400) === 4);
check("smoothRecedeAdoptLatest",
      smoothedRoadNearTextM(5.0, 510) === 5.0);
// 4↔5 抖動不閃
roadNearShown = null; roadNearCandidateDir = 0;
smoothedRoadNearTextM(4, 0);
var jitter = [5,4,5,4,5,4].map(function (v, i) {
  return smoothedRoadNearTextM(v, (i + 1) * 100);
});
check("smoothJitter", jitter.every(function (v) {
  return v === 4; }), jitter.join(","));
check("smoothJumpImmediate", smoothedRoadNearTextM(7, 1000) === 7);
// stale epoch
var gate = createStaleAnnounceGate();
var e1 = gate.enterStale(0);
check("staleEnterOnce", e1.announce && e1.clear, JSON.stringify(e1));
var e2 = gate.enterStale(100);
check("staleEnterRepeatNoClear", !e2.announce && !e2.clear);
check("recoveryFirst", gate.tryRecovery(200, false));
var e3 = gate.enterStale(400);
check("staleJitterNoSpam", !e3.announce && e3.clear);
check("recoveryMinInterval", !gate.tryRecovery(600, false));
check("recoveryAfterInterval", gate.tryRecovery(3300, false));
gate.enterStale(3400);
check("recoveryUrgentException", gate.tryRecovery(3500, true));
// waiting × 授權矩陣
["denied","restricted","reducedAccuracy","notDetermined"]
  .forEach(function (issue) {
    var ra = {status:"waiting", waitingReason:"loadShed",
      retryInS: 9, authorizationIssue: issue,
      statusText:"前方車路：裝置降載，道路層已暫停",
      nearestRoadM:null, onRoad:false};
    var label = roadStatusLabel(ra);
    check("waitingAuth-" + issue,
      (label.indexOf("系統設定") >= 0 ||
       label.indexOf("授權") >= 0) &&
      label.indexOf("秒後重試") > label.indexOf("降載"),
      label);
    var ra2 = Object.assign({}, ra, {statusText: label});
    var label2 = roadStatusLabel(ra2);
    check("waitingAuthIdempotent-" + issue,
      label2 === label, label2);
    var empty = roadStatusLabel({status:"waiting",
      waitingReason:null, retryInS:null,
      authorizationIssue: issue, statusText:"",
      nearestRoadM:null, onRoad:false});
    check("waitingAuthEmpty-" + issue, empty.length > 0, empty);
  });
var inc = roadStatusLabel({status:"waiting",
  waitingReason:"querying", retryInS:5,
  authorizationIssue:"denied",
  statusText:"前方車路：地圖查詢中·地圖不完整",
  nearestRoadM:null, onRoad:false});
check("waitingAuthBeforeTail",
  inc.indexOf("系統設定") < inc.indexOf("地圖不完整") &&
  inc.indexOf("地圖不完整") < inc.indexOf("秒後重試"), inc);
// DT 長文案膠囊
var measureCalls = 0;
var ctx = {font: "", measureText: function (t) {
  measureCalls++; return {width: t.length * 12}; }};
var longRa = {status:"poorGPS", nearestRoadM:null,
  onRoad:false, retryInS:null, authorizationIssue:"denied",
  statusText:"誤差大，前方車路：定位誤差，無法定距，" +
    "未提示不代表無路口 · 寬度來源車道數 · " +
    "© OpenStreetMap contributors"};
var fit = fitRoadCapsuleText(ctx, 320, longRa, 2);
check("dtCapsuleTwoLines", fit && fit.lines.length === 2,
      fit && fit.text);
check("dtCapsuleKeepsPriority",
  fit.text.indexOf("誤差") >= 0 &&
  fit.text.indexOf("無法定距") >= 0 &&
  fit.text.indexOf("系統設定") >= 0, fit.text);
check("dtCapsuleDropsLow",
  fit.text.indexOf("OpenStreetMap") < 0 &&
  fit.text.indexOf("寬度來源") < 0, fit.text);
check("dtCapsuleHeight", fit.h === Math.ceil(37 * 2), fit.h);
var callsBefore = measureCalls;
measureTextWidth(ctx, "快取測試");
measureTextWidth(ctx, "快取測試");
check("measureCacheHit", measureCalls === callsBefore + 1,
      measureCalls);
// 標籤 reserve：danger 不被低價值圖例推離
var placed = [];
reserveLabelRect(placed, 90, 90, 60, 20, 9);
var dangerPos = placeLabelCenter(placed, 120, 100, 40, 14,
                                 300, 300, 1);
check("dangerIgnoresLegend",
  dangerPos[0] === 120 && dangerPos[1] === 100,
  dangerPos.join(","));
var placed2 = [];
reserveLabelRect(placed2, 90, 90, 60, 20, 9);
var cautionPos = placeLabelCenter(placed2, 120, 100, 40, 14,
                                  300, 300, 2);
check("cautionAvoidsLegend",
  !(cautionPos[0] === 120 && cautionPos[1] === 100),
  cautionPos.join(","));
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_strip_and_road_edges(self):
        self._run(r"""
var fail = 0;
function check(name, cond, extra) {
  if (!cond) { fail++; console.log("FAIL", name, extra); }
}
var vis = {rows: [
  {dist: 0.4, left: -0.2, right: 0.8},
  {dist: 0.6, left: -1.5, right: 0.6},
  {dist: 0.8, left: -0.5, right: 2.5},
  {dist: 1.0, left: -2, right: 3}]};
var quads = visibleStripQuads(vis);
check("stripQuads", quads && quads.length === 3);
check("stripNoOverflow", quads.every(function (q, i) {
  return q[0][1] === vis.rows[i].dist &&
         q[2][1] === vis.rows[i + 1].dist &&
         q[0][0] >= vis.rows[i].left &&
         q[1][0] <= vis.rows[i].right;
}));
check("stripMismatchNull", visibleStripQuads({
  left: [{lat:-1,dist:1},{lat:-2,dist:2}],
  right: [{lat:1,dist:1}]}) === null);
var concave = [[0,0],[3,0],[3,3],[1.5,1],[0,3]];
var tris = triangulatePolygon(concave);
check("concaveTriangulate", tris.length >= 2, tris.length);
var edges = roadEdgesOf([[0,0],[0,10],[1,10],[1,0]], 10);
var grades = {};
edges.forEach(function (e) { grades[e.grade] = true; });
check("edgeSplitGrades", grades[0] && grades[1] && grades[2],
      JSON.stringify(edges));
check("edgeSplitBounded", edges.length <= 24, edges.length);
var boundOnly = roadEdgesOf(
  [[-3.8,0],[3.8,0],[3.8,10],[-3.8,10]], 10);
check("edgeBoundExcluded", boundOnly.every(function (e) {
  return !(Math.abs(e.a[0]) === 3.8 &&
           Math.abs(e.b[0]) === 3.8);
}), JSON.stringify(boundOnly));
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_q2_matrix_blacklist_precision_enums(self):
        # Q2 第1/2/3/9項：status×kind 矩陣只清顯示欄、
        # 單點黑名單排除區間/腳邊/定位誤差、uncertainty
        # ×accuracy 交叉、display-only 未知枚舉欄位級
        # 降級、補句 status ok 閘、冪等。
        self._run(r"""
var seg = [[-1,2],[1,2],[1,8],[-1,8]];
function base(o) {
  var r = {status:"ok", displayRangeM:10, nearestRoadM:5,
    onRoad:false, sideRoad:false, accuracyM:1,
    displayNearestM:5, uncertaintyM:1,
    distanceKind:"integer", sideDirection:null,
    sideShallow:null, widthSource:"width",
    nearestWidthM:7, waitingReason:null, retryInS:null,
    authorizationIssue:null,
    statusText:"前方入路約 5 公尺，請留意", segments:[seg]};
  Object.assign(r, o || {}); return r;
}
var cleared = {displayRangeM:6, nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[]};
function wc(o) { return base(Object.assign({}, cleared, o)); }
var fail = 0;
function check(name, cond, out) {
  if (!cond) { fail++; console.log("FAIL", name,
    JSON.stringify(out)); }
}
function san(r) {
  return sanitizeRoadAhead(JSON.parse(JSON.stringify(r)),
                           r.displayRangeM);
}
var out = san(base());
check("okIntegerKept", out.distanceKind === "integer" &&
  out.displayNearestM === 5 &&
  out.statusText.indexOf("約 5 公尺") >= 0, out);
// 矩陣：waiting/error/headingUnknown/noRoad
out = san(wc({status:"waiting", waitingReason:"querying",
  retryInS:9, authorizationIssue:"denied",
  statusText:"前方入路約 5 公尺·地圖不完整"}));
check("waitingMatrix", out.status === "waiting" &&
  out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.waitingReason === "querying" && out.retryInS === 9 &&
  out.authorizationIssue === "denied" &&
  out.statusText.indexOf("無法定距") >= 0 &&
  out.statusText.indexOf("地圖不完整") >= 0 &&
  out.statusText.indexOf("約 5") < 0, out);
var twice = sanitizeRoadAhead(
  JSON.parse(JSON.stringify(out)), out.displayRangeM);
check("matrixIdempotent", twice.distanceKind === "unknown" &&
  twice.statusText === out.statusText &&
  twice.waitingReason === "querying", twice);
out = san(wc({status:"error", distanceKind:"interval",
  authorizationIssue:"denied",
  statusText:"前方入路約 3–5 公尺"}));
check("errorMatrixIntervalRewritten",
  out.status === "error" && out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.authorizationIssue === "denied" &&
  out.statusText.indexOf("無法定距") >= 0, out);
out = san(wc({status:"headingUnknown"}));
check("headingMatrix", out.distanceKind === "unknown" &&
  out.displayNearestM === null, out);
out = san(base({status:"noRoad", nearestRoadM:null,
  widthSource:null, nearestWidthM:null, segments:[],
  statusText:"前方入路約 5 公尺，未提示不代表無路口"}));
check("noRoadMatrix", out.status === "noRoad" &&
  out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.statusText.indexOf("約 5") < 0, out);
// poorGPS 合法組合與黑名單排除
out = san(wc({status:"poorGPS", distanceKind:"interval",
  displayNearestM:5, uncertaintyM:3, accuracyM:8,
  statusText:"附近可能有車路，前方入路約 3–5 公尺"}));
check("poorGPSIntervalKept", out.distanceKind === "interval" &&
  out.displayNearestM === 5 &&
  out.statusText.indexOf("3–5") >= 0, out);
out = san(wc({status:"poorGPS", distanceKind:"interval",
  displayNearestM:5, uncertaintyM:3, accuracyM:8,
  statusText:"前方入路可能在腳邊至 5 公尺"}));
check("poorGPSFootIntervalKept",
  out.statusText.indexOf("腳邊至 5 公尺") >= 0, out);
out = san(wc({status:"poorGPS", onRoad:true,
  distanceKind:"onRoad", displayNearestM:5,
  statusText:"可能已在車道上（定位誤差約7公尺，僅供參考）"}));
check("poorGPSOnRoadErrorKept",
  out.distanceKind === "onRoad" &&
  out.displayNearestM === null &&
  out.statusText.indexOf("定位誤差約7公尺") >= 0, out);
out = san(wc({status:"poorGPS", sideRoad:true,
  distanceKind:"sideOnly", displayNearestM:5,
  sideDirection:"left", sideShallow:false,
  statusText:"左側前方可能有車路邊緣，僅供參考"}));
check("poorGPSSideOnlyKept", out.distanceKind === "sideOnly" &&
  out.displayNearestM === null &&
  out.sideDirection === "left", out);
out = san(wc({status:"poorGPS", distanceKind:"unknown",
  displayNearestM:null,
  statusText:"最近邊約 5 公尺·地圖不完整"}));
check("blacklistNearestEdge",
  out.statusText.indexOf("無法定距") >= 0 &&
  out.statusText.indexOf("地圖不完整") >= 0 &&
  out.statusText.indexOf("約 5") < 0, out);
// sideRoad / onRoad 矩陣
out = san(base({status:"sideRoad", sideRoad:true,
  nearestRoadM:null, widthSource:null, nearestWidthM:null,
  segments:[], sideDirection:"right", sideShallow:true}));
check("sideRoadIntegerClearedSideKept",
  out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.sideDirection === "right" &&
  out.statusText.indexOf("約 5") < 0, out);
out = san(base({status:"sideRoad", sideRoad:true,
  nearestRoadM:null, widthSource:null, nearestWidthM:null,
  segments:[], distanceKind:"sideOnly",
  displayNearestM:null, sideDirection:"right",
  statusText:"右側前方有車路邊緣，請留意"}));
check("sideRoadSideOnlyKept",
  out.distanceKind === "sideOnly", out);
out = san(base({status:"onRoad", onRoad:true,
  nearestRoadM:0, sideDirection:"left", sideShallow:false,
  segments:[[[-1,-0.4],[1,-0.4],[1,4],[-1,4]]]}));
check("onRoadIntegerSideCleared",
  out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.sideDirection === null, out);
out = san(base({status:"onRoad", onRoad:true,
  nearestRoadM:0, distanceKind:"footEdge",
  segments:[[[-1,-0.4],[1,-0.4],[1,4],[-1,4]]],
  statusText:"車路邊已在腳邊或身旁（未判定在車道上）"}));
check("onRoadFootEdgeDisplayNull",
  out.distanceKind === "footEdge" &&
  out.displayNearestM === null, out);
// ok 其餘 kind 與舊殼缺欄
out = san(base({distanceKind:"interval", uncertaintyM:3,
  statusText:"前方入路約 3–5 公尺"}));
check("okIntervalKept", out.distanceKind === "interval" &&
  out.statusText.indexOf("3–5") >= 0, out);
out = san(base({distanceKind:"unknown",
  displayNearestM:null}));
check("okUnknownSingleRewritten",
  out.statusText.indexOf("無法定距") >= 0, out);
out = san(base({distanceKind:"footEdge",
  statusText:"車路邊已在腳邊或身旁（未判定在車道上）"}));
check("okFootEdgeKept", out.distanceKind === "footEdge" &&
  out.displayNearestM === 5, out);
var oldShell = base();
["displayNearestM","uncertaintyM","distanceKind",
 "sideDirection","sideShallow"].forEach(function (k) {
  delete oldShell[k];
});
out = san(oldShell);
check("oldShellMissingDisplayFields",
  out.status === "ok" &&
  out.statusText.indexOf("約 5 公尺") >= 0, out);
out = san(base({distanceKind:"onRoad"}));
check("okOnRoadKindCleared", out.distanceKind === "unknown" &&
  out.displayNearestM === null, out);
out = san(base({distanceKind:"sideOnly"}));
check("okSideOnlyKindCleared",
  out.distanceKind === "unknown" &&
  out.displayNearestM === null, out);
// 精度交叉
out = san(base({uncertaintyM:1.4, accuracyM:3}));
check("uncertaintyCrossDowngrade",
  out.distanceKind === "interval" &&
  out.statusText.indexOf("無法定距") >= 0, out);
out = san(base({uncertaintyM:1.4, accuracyM:1.5}));
check("uncertaintyCrossBoundaryKept",
  out.distanceKind === "integer", out);
out = san(base({uncertaintyM:null, accuracyM:1}));
check("integerNoUncertaintyUnknown",
  out.distanceKind === "unknown" &&
  out.displayNearestM === null, out);
// 未知枚舉欄位級降級
out = san(base({distanceKind:"banana"}));
check("unknownKindFieldDowngrade", out.status === "ok" &&
  out.distanceKind === "unknown" &&
  out.displayNearestM === null &&
  out.segments.length === 1 &&
  out.statusText.indexOf("無法定距") >= 0, out);
out = san(base({sideDirection:"banana", sideShallow:true}));
check("unknownSideFieldDowngrade", out.status === "ok" &&
  out.sideDirection === null && out.sideShallow === null,
  out);
out = san(wc({status:"waiting", waitingReason:"banana",
  distanceKind:null, displayNearestM:null, statusText:""}));
check("unknownWaitingReasonSynthesized",
  out.status === "waiting" && out.waitingReason === null &&
  out.statusText.length > 0, out);
out = san(base({widthSource:"banana"}));
check("unknownWidthSourceFieldDowngrade",
  out.status === "ok" && out.widthSource === null &&
  out.nearestWidthM === null, out);
out = san(wc({status:"waiting", waitingReason:"querying",
  authorizationIssue:"banana", distanceKind:null,
  displayNearestM:null,
  statusText:"前方車路：地圖查詢中"}));
check("unknownAuthFieldDowngrade",
  out.status === "waiting" &&
  out.authorizationIssue === null, out);
// 補句 status ok 閘
roadNearShown = null; roadNearCandidateDir = 0;
var labelPoor = roadStatusLabel({status:"poorGPS",
  statusText:"定位誤差大", nearestRoadM:5,
  displayNearestM:5, distanceKind:"integer",
  onRoad:false});
check("supplementGatePoorGPS",
  labelPoor.indexOf("前方入路約") < 0, labelPoor);
roadNearShown = null; roadNearCandidateDir = 0;
var labelOk = roadStatusLabel({status:"ok",
  statusText:"前方車路", nearestRoadM:5,
  displayNearestM:5, distanceKind:"integer",
  onRoad:false});
check("supplementOk", labelOk.indexOf("前方入路約 5 公尺") >= 0,
  labelOk);
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_q2_gap_edge_capsule_label(self):
        # Q2 第4/5/6/11項：gap runs、edge 邊界歸屬、
        # 膠囊結構化降級＋關鍵詞 fitting、label fallback
        # prio。
        self._run(r"""
var fail = 0;
function check(name, cond, extra) {
  if (!cond) { fail++; console.log("FAIL", name, extra); }
}
function row(d) { return {dist:d, left:-1, right:1}; }
var visGap = {rows:[row(0.4), row(0.6), row(2), row(2.2),
                    row(5)]};
var quads = visibleStripQuads(visGap);
check("gapRunsQuads", quads && quads.length === 2 &&
  quads[0][0][1] === 0.4 && quads[0][2][1] === 0.6 &&
  quads[1][0][1] === 2 && quads[1][2][1] === 2.2,
  JSON.stringify(quads));
var polys = corridorPolysOf(visGap, 0.3, 6);
check("gapCorridorPerRun", polys.length === 2 &&
  polys.every(function (p) {
    return Math.abs(polygonAreaAbs(p) - 0.12) < 1e-9;
  }), JSON.stringify(polys));
check("isolatedRowNoQuad",
  visibleStripQuads({rows:[row(1), row(3)]}).length === 0);
// edge 邊界：最近點恰 3 不得 deep、恰 6 必須 pale
var e3 = roadEdgesOf([[0,3],[1,3],[1,10],[0,10]], 10);
check("edgeAt3NotDeep", e3.some(function (e) {
  return Math.abs(e.a[1] - 3) < 0.01 && e.grade >= 1;
}) && e3.every(function (e) {
  var d = Math.hypot(e.a[0], e.a[1]);
  return d < 3 - 1e-6 || e.grade >= 1;
}), JSON.stringify(e3));
var e6 = roadEdgesOf([[0,6],[1,6],[1,10],[0,10]], 10);
check("edgeAt6Pale", e6.some(function (e) {
  return Math.abs(e.a[1] - 6) < 0.01 && e.grade === 2;
}), JSON.stringify(e6));
var eLong = roadEdgesOf([[0,0],[0,10],[1,10],[1,0]], 10);
check("edgeLongGrades", [0,1,2].every(function (g) {
  return eLong.some(function (e) { return e.grade === g; });
}), JSON.stringify(eLong));
// 膠囊降級結構化＋原文 fallback
check("capsuleDegradedInterval",
  roadStatusDegraded({status:"ok",
    distanceKind:"interval"}, "前方入路約 3–5 公尺"));
check("capsuleDegradedUnknown",
  roadStatusDegraded({status:"ok",
    distanceKind:"unknown"}, "前方車路"));
check("capsuleDegradedUncertainty",
  roadStatusDegraded({status:"ok", distanceKind:"integer",
    uncertaintyM:2, accuracyM:1}, "前方入路約 5 公尺"));
check("capsuleDegradedAccuracy",
  roadStatusDegraded({status:"ok", distanceKind:"integer",
    uncertaintyM:1, accuracyM:6}, "前方入路約 5 公尺"));
check("capsuleNotDegraded",
  !roadStatusDegraded({status:"ok", distanceKind:"integer",
    uncertaintyM:1, accuracyM:3}, "前方入路約 5 公尺"));
check("capsuleDegradedOldShellTag",
  roadStatusDegraded({status:"ok"}, "誤差大·前方車路"));
// fitting 不截降級關鍵詞、允許 3 行
var ctx = {font:"", measureText:function (t) {
  return {width:t.length * 12}; }};
var longRa = {status:"waiting", waitingReason:"backoff",
  retryInS:9, authorizationIssue:null, nearestRoadM:null,
  onRoad:false,
  statusText:"前方車路：地圖查詢退避中，道路層已縮回" +
    " 6 公尺，未提示不代表無路口，請自己看路並留意" +
    "前方路口與車流變化"};
var fit = fitRoadCapsuleText(ctx, 200, longRa, 1);
check("fitKeepsDegradeKeywords", fit &&
  fit.text.indexOf("退避") >= 0 &&
  fit.text.indexOf("縮回") >= 0 &&
  fit.lines.length <= 3 && fit.degraded === true,
  fit && fit.text);
var queryRa = {status:"waiting", waitingReason:"querying",
  retryInS:null, authorizationIssue:null,
  nearestRoadM:null, onRoad:false,
  statusText:"前方車路：地圖查詢中，雷達顯示維持" +
    " 6 公尺，未提示不代表無路口，請自己看路並留意" +
    "前方路口與車流變化與側邊車輛"};
var fit2 = fitRoadCapsuleText(ctx, 180, queryRa, 1);
check("fitKeepsQueryingKeyword", fit2 &&
  fit2.text.indexOf("查詢中") >= 0 &&
  fit2.text.indexOf("維持") >= 0 &&
  fit2.lines.length <= 3, fit2 && fit2.text);
// label fallback：danger 不蓋 danger 盒、可蓋圖例
var placed = [{x:100, y:93, w:40, h:14, prio:1}];
var pos = placeLabelCenter(placed, 120, 100, 40, 14,
                           300, 300, 1);
check("dangerLabelAvoidsDangerBox",
  !(pos[0] === 120 && pos[1] === 100), pos.join(","));
var placedLegend = [{x:90, y:90, w:60, h:20, prio:9}];
var posLegend = placeLabelCenter(placedLegend, 120, 100,
                                 40, 14, 300, 300, 1);
check("dangerLabelCoversLegend",
  posLegend[0] === 120 && posLegend[1] === 100,
  posLegend.join(","));
var placedFull = [{x:0, y:0, w:300, h:300, prio:5}];
placeLabelCenter(placedFull, 150, 150, 40, 14, 300, 300, 1);
check("labelFallbackPrioRecorded",
  placedFull[placedFull.length - 1].prio === 1,
  JSON.stringify(placedFull));
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_q2_effective_blue_announce_gl(self):
        # Q2 第7/12/13/14項：effectiveBanner、藍帶
        # coverageReady/鏡像/多邊形複驗、announce 節流、
        # GL context lost/restored、nativeControlSub
        # 中性與傾角單繪靜態契約。
        js_raw = BRIDGE_JS.read_text(encoding="utf-8")
        for needle in ("webglcontextlost",
                       "webglcontextrestored",
                       "isContextLost",
                       "車路與背景控制",
                       "roadAheadEnabled",
                       "coverageReady",
                       "走廊未全覆蓋",
                       "未確認前方淨空",
                       "tiltChipRect(w, h)"):
            self.assertIn(needle, js_raw)
        self.assertNotIn("2D 角度膠囊", js_raw)
        self.assertGreaterEqual(js_raw.count("tiltChipRect(w, h)"), 2)
        self._run(r"""
var fail = 0;
function check(name, cond, extra) {
  if (!cond) { fail++; console.log("FAIL", name, extra); }
}
function visRows(maxD, half) {
  var rows = [];
  for (var d = 0.4; d <= maxD + 0.001; d += 0.2) {
    var dist = Math.round(d * 10) / 10;
    rows.push({dist:dist, left:-half, right:half});
  }
  return {rows:rows, nearD:0.4, coverageOk:null};
}
function payload(o) {
  var p = {seq:1, level:"clear", isRunning:true,
    gateReady:true, detectorReady:true, cameraReady:true,
    gyroReady:true, fps:30, blindZoneM:0.5, tiltDeg:70,
    tiltValid:true, rollDeg:0, hfovDeg:60,
    depthReady:true, depthFresh:true, depthAgeMs:0,
    soundReady:true, vibrationReady:true, muted:false,
    muteRemaining:0, wakeLockHeld:true,
    geometryCalibrated:true, depthScaleCalibrated:true,
    depthBackend:"YOLO26n-depth",
    bannerText:"✓ 偵測中，沒有立即警告，仍請自己看路",
    nearestTitle:"沒有偵測到障礙物", nearestSub:"",
    settings:{phoneHeightM:1.2, depthOn:true,
      soundOn:true, vibrationOn:true},
    bev:{rangeM:6, corridorHalfM:0.3, hfovDeg:60,
      blindZoneM:0.5, gateReady:true}};
  Object.assign(p, o || {}); return p;
}
var vis6 = visRows(6, 1);
delete vis6.coverageOk;
check("visibleCoverageOk", visibleCoverageOk(vis6));
check("visibleCoverageShort",
  !visibleCoverageOk(visRows(3, 1)));
var visNarrow = visRows(6, 0.1);
delete visNarrow.coverageOk;
check("visibleCoverageNarrow",
  !visibleCoverageOk(visNarrow));
// effective banner
var pDeg = payload({depthFresh:false});
var effText = effectiveBannerText(pDeg, {eff:"degraded"});
check("effectiveBannerDegraded",
  effText.indexOf("未全覆蓋（深度未確認）") >= 0 &&
  effText.indexOf("✓") < 0 &&
  effText.indexOf("沒有立即警告") < 0, effText);
check("effectiveBannerCautionKept",
  effectiveBannerText(payload({
    bannerText:"⚠ 注意 — 停下"}), {eff:"caution"}) ===
    "⚠ 注意 — 停下");
check("effectiveTitleDegraded",
  effectiveNearestTitle(pDeg, {eff:"degraded"}) ===
    "未確認前方淨空");
check("effectiveSubCautionAppends",
  effectiveNearestSub(payload({depthFresh:false,
    nearestSub:"接近中"}), {eff:"caution"})
    .indexOf("未全覆蓋（深度未確認）") >= 0);
var longSub = effectiveNearestSub(payload({depthFresh:false,
  nearestSub:"幾何與深度不一致，取較近；框底裁切，距離不超過盲區 · " +
    "請停下，確認左右再走 · 音量為 0，警告聲聽不到 · " +
    "障礙物過多或近距目標未確認 · 距離未校準，僅供參考 · " +
    "前方覆蓋不足，不給閃避方向"}), {eff:"danger"});
check("effectiveSubShortNoLongText",
  longSub.length <= 40 &&
  longSub.indexOf("幾何與深度不一致") < 0 &&
  longSub.indexOf("障礙物過多") < 0 &&
  longSub.indexOf("不給閃避方向") >= 0 &&
  longSub.indexOf("警告聲聽不到") < 0 &&
  longSub.indexOf("音量") < 0);
check("directionBlocked",
  directionBlockedText({nearestSub:
    "前方阻擋，請停下，不給閃避方向"})
    .indexOf("不給閃避方向") >= 0);
// 藍帶 coverageReady 欄與鏡像
var pCov = payload();
pCov.bev.coverageReady = true;
check("coverageReadyFieldTrue",
  coverageReadyOf(pCov, vis6));
pCov.bev.coverageReady = false;
check("coverageReadyFieldFalse",
  !coverageReadyOf(pCov, vis6));
pCov.bev.coverageReady = true;
check("coverageReadyPolygonReverify",
  !coverageReadyOf(pCov, visRows(3, 1)));
var pMirror = payload();
check("coverageMirrorOldShell",
  coverageReadyOf(pMirror, vis6));
check("coverageMirrorDepthStale",
  !coverageReadyOf(payload({depthFresh:false}), vis6));
check("coverageMirrorDegradedLevel",
  !coverageReadyOf(payload({level:"degraded"}), vis6));
// Q5 結構化降級消費 + banner 短版 + legend 右欄
var pQ5 = payload({level:"degraded",
  degradedReasons:[
    {id:"uncalibrated", severity:3, short:"未校準",
     text:"距離未校準，僅供參考", blocksDirection:false},
    {id:"coverage", severity:5, short:"覆蓋不足",
     text:"前方覆蓋不足，不給閃避方向",
     blocksDirection:true}],
  degradedReasonTexts:["距離未校準，僅供參考",
    "前方覆蓋不足，不給閃避方向", "額外降級說明"]});
check("degradedItemsUnionCount",
  degradedReasonItems(pQ5).length === 3,
  JSON.stringify(degradedReasonItems(pQ5)));
check("degradedShortNativeFirst",
  degradedShortReason(pQ5) === "覆蓋不足");
check("directionBlockedStructured",
  directionBlockedText(pQ5).indexOf("不給閃避方向") >= 0);
var shortDeg = shortBannerText(pQ5, {eff:"degraded",
  green:false}, false);
check("shortBannerDegradedCount",
  shortDeg.indexOf("未全覆蓋") >= 0 &&
  shortDeg.indexOf("等3項") >= 0, shortDeg);
var shortDanger = shortBannerText(payload({
  nearestTitle:"往左閃避", degradedReasons:[
    {id:"x", severity:1, short:"未校準", text:"未校準",
     blocksDirection:false}]}),
  {eff:"danger", green:false}, true);
check("shortBannerDangerLandscape",
  shortDanger === "⚠ 危險·往左閃避·降級1項", shortDanger);
check("shortBannerClearGreen",
  shortBannerText(payload(), {eff:"clear", green:true},
    false).indexOf("✓") === 0);
check("shortBannerClearNotGreenNoSafeClaim",
  shortBannerText(payload({depthFresh:false}),
    {eff:"clear", green:false}, false).indexOf("✓") < 0);
// maxCoveredM 把關藍帶
var pCovShort = payload();
pCovShort.bev.coverageReady = true;
pCovShort.bev.maxCoveredM = 4.2;
check("coverageMaxCoveredShortBlocks",
  !coverageReadyOf(pCovShort, vis6));
var pCovFull = payload();
pCovFull.bev.coverageReady = true;
pCovFull.bev.maxCoveredM = 6;
check("coverageMaxCoveredFullOk",
  coverageReadyOf(pCovFull, vis6));
var pCovDeg = payload({degradedReasons:[
  {id:"x", severity:1, short:"未校準", text:"未校準",
   blocksDirection:false}]});
pCovDeg.bev.coverageReady = true;
pCovDeg.bev.maxCoveredM = 6;
check("coverageDegradedBlocksBlue",
  !coverageReadyOf(pCovDeg, vis6));
// sanitize 畸形換 sentinel 不丟棄
var pBad = {degradedReasons:"nope",
  degradedReasonTexts:[123]};
sanitizeDegradedReasons(pBad);
check("sanitizeDegradedSentinel",
  pBad.degradedReasons.length === 1 &&
  pBad.degradedReasons[0].blocksDirection === true &&
  pBad.degradedReasonTexts.length === 1);
// legend 兩行右欄：x>=ego+16、寬不足只留歸屬不截斷
function fakeCtx() {
  return {font:"", fillStyle:"", textAlign:"",
    textBaseline:"", drawn:[],
    measureText:function (t) {
      var size = parseFloat(this.font) || 10;
      return {width: t.length * size * 0.6}; },
    fillRect:function () {},
    fillText:function (t, x, y) {
      this.drawn.push({t:t, x:x, y:y}); }};
}
var lctx = fakeCtx();
var lrect = roadLegendRect(lctx, 390, 400,
  {attribution:"© OpenStreetMap contributors"}, true);
check("legendRightColumnX", lrect.x >= 390 / 2 + 16,
  JSON.stringify(lrect));
check("legendTwoLines", lrect.lines.length === 2 &&
  lrect.lines[1].indexOf("OpenStreetMap") >= 0,
  JSON.stringify(lrect.lines));
var lctxNarrow = fakeCtx();
var lrectNarrow = roadLegendRect(lctxNarrow, 200, 400,
  {attribution:"© OpenStreetMap contributors"}, true);
check("legendNarrowAttributionOnly",
  lrectNarrow.lines.length === 1 &&
  lrectNarrow.lines[0] ===
    "© OpenStreetMap contributors" &&
  lrectNarrow.x >= 200 / 2 + 16,
  JSON.stringify(lrectNarrow));
var tctx = fakeCtx();
var trect = drawTopLegend(tctx, 390, 8,
  ["亮區=可見·暗區=未覆蓋", "藍帶60cm"]);
check("topLegendRightColumn",
  trect && trect.x >= 390 / 2 + 16 &&
  trect.w <= 390 / 2 - 28 + 0.001,
  JSON.stringify(trect));
// announce 節流
check("announceSameKeyUrgentBlocked",
  !announceDecision("k", "k", false, true, true, 5000, 0));
check("announceFirstEntryNotBlocked",
  announceDecision("k", "old", true, true, true, 5000, 4900));
check("announceUrgentRecentMerged",
  !announceDecision("k", "old", true, false, true, 5000, 0));
check("announceUrgentMinInterval",
  !announceDecision("k", "old", false, false, true, 500, 0) &&
  announceDecision("k", "old", false, false, true, 1500, 0));
check("announceNonUrgentRecent",
  !announceDecision("k", "old", true, true, false, 5000, 0));
// GL context lost/restored
var prevented = false;
gl3d = {}; glProg = {}; glBuf = {}; gl3dFailed = true;
handleGLContextLost({preventDefault:function () {
  prevented = true; }});
check("glLost", prevented && glContextLost &&
  gl3d === null && glProg === null && !gl3dFailed);
last = {seq:1}; staleShown = false; drawBevCalls = 0;
handleGLContextRestored();
check("glRestored", !glContextLost && drawBevCalls === 1 &&
  !gl3dFailed);
console.log(fail ? "FAILURES " + fail : "ALL PASS");
process.exit(fail ? 1 : 0);
""")

    def test_privacy_copy_consistency(self):
        js_raw = BRIDGE_JS.read_text(encoding="utf-8")
        html = INDEX_HTML.read_text(encoding="utf-8")
        cond = ("影像不上傳；若前方車路開啟，偵測中查詢座標"
                "會送至 Overpass（見設定說明）")
        self.assertGreaterEqual(html.count(cond), 3)
        self.assertNotIn("影像不會上傳", html)
        self.assertNotIn("影像不會上傳", js_raw)
        self.assertGreaterEqual(
            js_raw.count("IMAGE_PRIVACY_TEXT"), 3)
        self.assertIn("24–36 公尺（依目前參數，預設 30）", html)
        self.assertIn("約每 9–15 公尺", html)
        self.assertIn("座標與地圖快取僅保留在記憶體", html)
        self.assertIn("車路診斷狀態僅保留在記憶體、不落盤", html)
        self.assertNotIn("診斷", html.split("車路診斷狀態")[0]
                         .rsplit("。", 1)[-1] + "保留 7 天")
        self.assertNotIn("保留 7 天", html)
        # 清除 hint：index 初始 == bridge 常數逐字
        m = re.search(r"var CLEAR_SETTINGS_HINT =\s*(.*?);",
                      js_raw, re.S)
        self.assertIsNotNone(m)
        const_text = "".join(re.findall(r'"([^"]*)"', m.group(1)))
        self.assertIn(const_text, html)
        for needle in ("預覽小窗開", "PiP 浮窗關",
                       "自動步速關", "前方車路關",
                       "AR 牆面關", "深度模型 YOLO26n-depth"):
            self.assertIn(needle, const_text)
        self.assertIn(
            '"偵測中不可清除設定，請先停止偵測。"'
            " + CLEAR_SETTINGS_HINT", js_raw)


class UiLayoutContractTest(unittest.TestCase):
    """UI 版面幾何契約（Q1）：單一幾何真相
    （--preview-w/--chrome-h/--actions-h）＋明確
    讓位優先序（緊急停止 > globalBanner > pill >
    hero/banner > preview > radar 高度，radar 唯一
    flex 吸收者）。以公式完整性＋數值預算驗算錨定
    行為，不用 raw needle 假綠：公式被改小/覆蓋
    規則回歸/寫死座標回歸即紅。"""

    @staticmethod
    def _css_vars(css, dark=False):
        """抽 :root 變數（dark=True 抽深色 media 內
        :root），值正規化空白後回 dict。"""
        if dark:
            start = css.index(
                "@media (prefers-color-scheme:dark)")
            css = css[start:]
        root = css[css.index(":root{"):]
        depth = 0
        end = 0
        for i, ch in enumerate(root):
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    end = i
                    break
        body = root[:end]
        body = re.sub(r"/\*.*?\*/", "", body, flags=re.S)
        out = {}
        for name, value in re.findall(
                r"(--[\w-]+)\s*:\s*([^;]+);", body):
            out[name] = re.sub(r"\s+", "", value)
        return out

    def test_ui_layout_contract(self):
        css = (ROOT / "WebUI" / "style.css").read_text(
            encoding="utf-8")
        html = INDEX_HTML.read_text(encoding="utf-8")
        js = BRIDGE_JS.read_text(encoding="utf-8")
        content = (ROOT / "App" / "ContentView.swift").read_text(
            encoding="utf-8")
        preview = (ROOT / "App" / "PreviewOverlay.swift").read_text(
            encoding="utf-8")
        tokens = (ROOT / "tokens.css").read_text(
            encoding="utf-8")
        css_code = re.sub(r"\s+", "", re.sub(
            r"/\*.*?\*/", "", css, flags=re.S))

        # 全版灰底同值、無氛圍漸層、語意字色定版值
        self.assertIn("--canvas:#C8CCCF", css)
        self.assertIn("#C8CCCF", content)
        self.assertIn("--atmosphere-scenic:none", css)
        self.assertNotIn("radial-gradient(50vw", css)
        for needle in ("--danger:#A83A24", "--amber:#7C5514",
                       "--ink-2:#4A4A4F", "--ok:#2F6245"):
            self.assertIn(needle, css)

        # tokens 同步：style.css 執行副本與 tokens.css
        # 設計來源共用變數（淺/深）值必須一致；style
        # 專屬變數（語意 ink/bg、幾何 var）不在此列。
        shared = ["--canvas", "--well", "--hairline",
                  "--glass-panel", "--glass-clear", "--rim",
                  "--rim-gradient", "--ink", "--ink-2",
                  "--ink-3", "--ink-on-glow", "--amber",
                  "--glow", "--mist", "--glass-blur",
                  "--shadow-panel", "--shadow-chip",
                  "--radius-ribbon", "--radius-tile",
                  "--radius-panel", "--radius-hero",
                  "--radius-full", "--focus-ring",
                  "--press-scale", "--press-opacity"]
        for dark in (False, True):
            style_vars = self._css_vars(css, dark=dark)
            token_vars = self._css_vars(tokens, dark=dark)
            for name in shared:
                if name in token_vars:
                    self.assertEqual(
                        style_vars.get(name),
                        token_vars[name],
                        f"{'dark' if dark else 'light'} {name}")
        # 深色語意色不得沿用淺色深紅/深綠
        dark_vars = self._css_vars(css, dark=True)
        self.assertEqual(dark_vars.get("--danger"), "#F0A08E")
        self.assertEqual(dark_vars.get("--ok"), "#8FD0A8")

        # 單一幾何真相：三 var 公式完整（數值錨定）
        light = self._css_vars(css)
        self.assertEqual(
            light["--preview-w"],
            "clamp(108px,calc(36vw-8.64px),144px)")
        self.assertEqual(light["--dt-hero"],
                         "min(var(--dt-scale,1),1.5)")
        self.assertEqual(light["--dt-banner"],
                         "min(var(--dt-scale,1),1.35)")
        self.assertEqual(light["--dt-actions"],
                         "min(var(--dt-scale,1),1.5)")
        self.assertEqual(
            light["--chrome-h"],
            "clamp(44px,calc(52px+(var(--dt-hero)-1)*34px),160px)")
        self.assertEqual(
            light["--actions-h"],
            "calc(66px+(var(--dt-actions)-1)*36px)")
        # 小寬/橫向只改 var 值，讓位規則全站一處
        self.assertIn("@media(max-width:359.5px)", css_code)
        self.assertIn("--preview-w:88px", css_code)
        self.assertIn("--preview-w:82.5px", css_code)
        self.assertEqual(
            css_code.count(
                ".wrap.preview-on.hero,.wrap.preview-on"
                ".banner{"),
            1, "preview 讓位規則只能一處（cascade P0）")
        self.assertIn(
            "padding-right:calc(var(--preview-w)+20px)",
            css_code)
        self.assertNotIn("padding-right:103px", css_code)
        self.assertNotIn(
            "clamp(108px,calc(36vw-8.64px),144px)+20px",
            css_code)
        # body 頂部預留讀 --chrome-h，不寫死 52
        self.assertIn(
            "env(safe-area-inset-top,0px)+var(--chrome-h)",
            css_code)
        self.assertNotIn(
            "env(safe-area-inset-top,0px)+52px", css_code)
        # prompt 區容納預覽公式以 var 推導
        self.assertIn(
            "min-height:calc(var(--preview-w)*1.3333+8px"
            "-var(--chrome-h))", css_code)

        # sheet bottom 只讀 --actions-h，寫死值全刪
        self.assertIn(
            "bottom:calc(var(--actions-h)+16px)", css_code)
        for banned in ("bottom:82px", "bottom:132px",
                       "bottom:72px", "top:124px",
                       "padding-right:118px"):
            self.assertNotIn(banned, css_code)
        self.assertIn(
            "calc(116px+(var(--dt-actions)-1)*48px)",
            css_code, "橫向 actions 兩列高公式")

        # BEV flex 1 1 0 + 固定地板、radar 吸收、按鈕高地板
        # （v1.44 空白修復：去 dvh/container-type/calc 除法）
        self.assertIn(".bev-wrap{flex:110;position:relative;", css_code)
        self.assertIn("min-height:120px", css_code)
        self.assertNotIn("dvh", css_code)
        self.assertNotIn("container-type", css_code)
        self.assertNotIn("@container", css_code)
        self.assertNotIn("min-height:260px", css_code)
        self.assertIn(
            ".actions.floating-actions.btn{min-height:54px",
            css_code)
        self.assertIn(
            ".actions.floating-actions.btn{min-height:48px",
            css_code)
        # banner/nearest-sub 不截斷尾端
        self.assertNotIn("-webkit-line-clamp", css_code)
        self.assertIn("var(--dt-banner)", css_code)
        self.assertIn("var(--dt-hero)", css_code)
        # top-stack 入流堆疊（global 上 intent 下）
        self.assertIn('class="top-stack"', html)
        self.assertLess(html.index('id="globalBanner"'),
                        html.index('id="intentNotice"'))
        self.assertIn(".top-stack{position:absolute",
                      css_code)
        self.assertIn("bev-low-note", html)
        self.assertIn(
            '.bev-wrap[data-bev-low="1"].bev-low-note',
            css_code)

        # 幾何預算驗算（手算五組，公式同上）：
        # preview_w(W,landscape)、chrome(dt)、
        # actions(dt,landscape)、pill avail 分級。
        def preview_w(w, landscape=False):
            if landscape:
                return 82.5
            if w < 360:
                return 88
            return min(max(0.36 * (w - 24), 108), 144)

        def chrome_h(dt):
            return max(52, 52 + (min(dt, 1.5) - 1) * 34)

        def actions_h(dt, landscape=False):
            if landscape:
                return 116 + (min(dt, 1.5) - 1) * 48
            return 66 + (min(dt, 1.5) - 1) * 36

        # 320x568：預覽 88、pill avail（無 chip）
        # 320-24-108=188 中級；有 chip(88+18) avail
        # 82 緊湊且右緣 118+82=200 < 預覽左緣 220。
        self.assertEqual(preview_w(320), 88)
        self.assertEqual(320 - 24 - (88 + 20), 188)
        self.assertEqual(320 - 24 - 106 - 108, 82)
        self.assertLess(12 + 106 + 82, 320 - 12 - 88)
        # 320 高度：chrome52+prompt130+bev下限
        # clamp(150,216,300)+actions66+gaps24<=568
        self.assertLessEqual(
            chrome_h(1) + 130 + 216 + actions_h(1) + 24, 568)
        # 375x667 / 393x852 預覽寬公式
        self.assertAlmostEqual(preview_w(375), 126.36, 1)
        self.assertAlmostEqual(preview_w(393), 132.84, 1)
        self.assertLessEqual(
            chrome_h(1) + 140 + 253 + actions_h(1) + 24, 667)
        # 568x320 橫向：chrome52+wrap260+底8=320，
        # actions116、prompt 144、sheet bottom 132
        self.assertEqual(320 - chrome_h(1) - 8, 260)
        self.assertEqual(actions_h(1, landscape=True), 116)
        self.assertEqual(260 - 116 - 6, 138)
        # DT max（dt=2 封頂分級）：chrome69、
        # actions84、banner 倍率 1.35 不全乘 2
        self.assertEqual(chrome_h(2), 69)
        self.assertEqual(actions_h(2), 84)
        # DT max 393x852：prompt 約 300（hero dt1.5
        # 兩行+sub 兩行+banner 三行 dt1.35），bev
        # 下限 300/1.5=200，實際 radar 約 376。
        self.assertLessEqual(
            chrome_h(2) + 300 + 200 + actions_h(2) + 24, 852)
        # DT max 小螢幕 375x667：bev 下限 253/1.5
        # 約 169，停止鈕不被擠出。
        self.assertLessEqual(
            chrome_h(2) + 300 + 169 + actions_h(2) + 24, 667)

        # 原生 pill：無 96 地板、分級門檻、lineLimit 2
        self.assertIn("maxWidth: max(52, avail)", content)
        self.assertNotIn("max(\n                                96,",
                         content)
        self.assertIn("avail >= 220", content)
        self.assertIn("avail >= 150", content)
        self.assertIn(".lineLimit(2)", content)
        self.assertIn("min(pillFontSize, 19.5)", content)
        self.assertIn("min(pipChipWidth, 88)", content)
        self.assertIn("min(pipChipHeight, 56)", content)
        # 預覽小寬讓位 + chip 左下 + × 觸控 44
        self.assertIn("CGSize(width: 88, height: 117)",
                      preview)
        self.assertIn("CGSize(width: 104, height: 139)",
                      preview)
        self.assertIn("CGSize(width: 82.5, height: 110)",
                      preview)
        self.assertIn(".overlay(alignment: .bottomLeading)",
                      preview)
        self.assertIn("minWidth: 44, minHeight: 44", preview)

        # sheet 條件保留 + 預覽抑制含 activeSheet
        self.assertIn("closeSheetsForInterrupt", content)
        self.assertIn("engine.pipArmedOrActive", content)
        self.assertIn("sheetIntentBeforeInterrupt", content)
        self.assertIn("|| activeSheet != nil", content)
        # Q6/Q8 接線
        for needle in ("ModelStore.deferredInstallStatus()",
                       "ModelStore.confirmStatus",
                       "ModelStore.lastSmokeDegradation",
                       "outcome.userMessage",
                       "webDiag.exportPreview(",
                       "webDiag.purgeDiagnostics()",
                       "ExportOptions.minimal"):
            self.assertIn(needle, content)
        # 死碼 diag 已移除、診斷入口含「診斷」
        self.assertNotIn("diagControlSheet", content)
        self.assertNotIn("case control, diag", content)
        self.assertIn('DisclosureGroup("診斷 log")', content)
        self.assertIn("狀態與診斷", html)
        # 入口語意：aria-haspopup、控制詞、兩段確認
        self.assertIn('aria-haspopup="dialog"', html)
        self.assertIn("⚙控制", content)
        self.assertIn("clear-settings-confirm", html)
        self.assertIn("確認清除已存設定", html)
        self.assertIn("預覽小窗開、警告聲音開、震動開", html)
        # 車路守衛：incomplete 進 pill、無 ⚠已查詢
        self.assertIn("incompleteRelevant", content)
        self.assertIn('"資料不完整"', content)
        # Web 原生入口只送事件、不持有開關真相
        self.assertIn('id="btnNativeControl"', html)
        self.assertIn("背景與車路（原生控制）", html)
        self.assertIn('send({ type: "openNativeControl" })', js)
        self.assertIn("ResizeObserver", js)
        # 圖例深灰面（不與頁面灰混淆）
        self.assertIn("深灰面=車路", js)
        # 提示區 + 無框 banner 左色條
        self.assertIn('class="prompt-zone"', html)
        self.assertIn("border-left:5px solid var(--amber)", css)
        self.assertIn("background:transparent", css)
        for banned in ("nativeStatusStrip", "pipRunningPill",
                       "roadRunningPill", "private var pipPillText"):
            self.assertNotIn(banned, content)
        for needle in ("private var controlPill",
                       "private var controlSheet",
                       "engine.pipDisplayState",
                       "engine.roadPillText",
                       "safeAreaInset(edge: .bottom"):
            self.assertIn(needle, content)


class PiPStateContractTest(unittest.TestCase):
    """PiP state 契約：事件/結果 enum 定版、雷達狀態
    預設誠實值（stale/閘門關/盲區滿）、arm/disarm/
    anchorHosted/updateWarning 轉移錨點（剔註解後查
    函式本體，註解寫了不算）、引擎 switch 全覆蓋。"""

    @classmethod
    def setUpClass(cls):
        cls.pip = PIP_SWIFT.read_text(encoding="utf-8")
        cls.pip_code = static_checks._strip_code_comments(
            cls.pip)
        cls.engine = ENGINE_SWIFT.read_text(encoding="utf-8")
        cls.engine_code = static_checks._strip_code_comments(
            cls.engine)

    def _body(self, anchor):
        return function_block(self.pip_code, anchor)

    def test_event_and_result_enums(self):
        self.assertEqual(
            swift_enum_cases(self.pip, "enum Kind: Sendable"), {
                "willStart": None, "started": None,
                "stopped": None, "failed": "String",
                "possibleChanged": "Bool", "disarmed": None})
        self.assertEqual(swift_enum_cases(
            self.pip, "enum PiPControllerArmResult"), {
                "armed": "generation: Int",
                "alreadyArmed": "generation: Int",
                "alreadyActive": "generation: Int",
                "anchorNotReady": None,
                "disarming": "generation: Int",
                "unsupported": None})
        self.assertEqual(swift_enum_cases(
            self.pip, "enum PiPControllerDisarmResult"), {
                "released": None,
                "stopping": "generation: Int",
                "notArmed": None})
        self.assertEqual(set(swift_enum_cases(
            self.pip, "enum PiPWarningLevel")),
            {"danger", "caution", "clear", "degraded"})

    def test_radar_state_honest_defaults(self):
        fields = {k: v for k, v in swift_struct_fields(
            self.pip, "struct PiPRadarState", 4).items()
            if not v[0].endswith("{")}  # 排除 computed property
        # 預設必須是「未知/未運行」：stale、閘門全關、盲區
        # 滿 6m、無牆/無路/無文案——預設值翻成樂觀即假綠。
        self.assertEqual(fields, {
            "obstacles": ("[PiPRadarObstacle]", "[]"),
            "isRunning": ("Bool", "false"),
            "gateReady": ("Bool", "false"),
            "coverageReady": ("Bool", "false"),
            "blindZoneM": ("Double", "6"),
            "visiblePolygon": ("[[Double]]", "[]"),
            "tiltDeg": ("Double?", "nil"),
            "stale": ("Bool", "true"),
            "updatedAtUptime": ("TimeInterval?", "nil"),
            "leftWallM": ("Double?", "nil"),
            "rightWallM": ("Double?", "nil"),
            "sideWallAttitudeStatus": ("AttitudeStatus",
                                       ".missing"),
            "roadRangeM": ("Double", "6"),
            "roadSegments": ("[[[Double]]]", "[]"),
            "roadLabel": ("String?", "nil"),
            "roadLabelShort": ("String?", "nil"),
            "roadFullText": ("String?", "nil"),
            "roadLabelKind": ("PiPRoadLabelKind", ".degraded"),
            "roadExpiresAtUptime": ("TimeInterval?", "nil"),
            # Q5 單調/連續時鐘錨點與車路精確語意：預設
            # nil = 未收到/未知，不可預設成即時/精確。
            "receivedContinuous": ("TimeInterval?", "nil"),
            "receivedUptime": ("TimeInterval?", "nil"),
            "roadExpiresAtContinuous": ("TimeInterval?",
                                        "nil"),
            "roadPrecise": ("Bool?", "nil"),
            "roadDistanceKind": ("String?", "nil")})
        obstacle = swift_struct_fields(
            self.pip, "struct PiPRadarObstacle", 4)
        self.assertEqual(
            {k: v[0] for k, v in obstacle.items()}, {
                "distM": "Double?", "latM": "Double?",
                "bearingDeg": "Double", "widthM": "Double?",
                "heightM": "Double?",
                "safetyHalfWidthM": "Double?",
                "widthTruncated": "Bool",
                "superClassRaw": "String",
                "level": "PiPWarningLevel", "tooClose": "Bool",
                "isTarget": "Bool"})

    def test_arm_transitions(self):
        body = self._body(
            "private func armInternal(explicit: Bool)")
        # 明確 arm 才解除自動重武裝抑制；anchorHosted 的
        # explicit:false 不可解除（使用者收窗後不自動重浮）
        self.assertIn(
            "if explicit { isAutoRearmSuppressed = false }",
            body)
        for needle in (".alreadyActive(generation:",
                       ".alreadyArmed(generation:",
                       ".disarming(generation:",
                       ".unsupported", ".anchorNotReady",
                       ".armed(generation: generation)"):
            self.assertIn(needle, body, needle)
        # generation 只在所有守衛通過、真的建立新一輪時
        # 遞增：守衛回絕不得燒 generation（舊事件過濾以
        # generation 為準，燒號會誤殺/誤放）。
        order = [body.index("if let current"),
                 body.index("if let retiring"),
                 body.index("isPictureInPictureSupported"),
                 body.index("readyAnchorWindow()"),
                 body.index("currentGeneration += 1")]
        self.assertEqual(order, sorted(order))
        # 新一輪不沿用舊警告/雷達：等待偵測灰底 + 空雷達
        self.assertIn('warningText = "等待偵測"', body)
        self.assertIn("warningLevel = .degraded", body)
        self.assertIn("radarState = PiPRadarState()", body)
        self.assertIn(
            "canStartPictureInPictureAutomaticallyFromInline"
            " = true", body)

    def test_disarm_transitions(self):
        body = self._body("func disarm() -> DisarmResult")
        self.assertIn("return .notArmed", body)
        self.assertIn(
            "return .stopping(generation: retiring.generation)",
            body)
        self.assertIn("return .released", body)
        # 浮起中 disarm：先關自動浮起、slot 轉 retiring
        # 延遲釋放，不立即 release（didStop 才結算）
        self.assertIn(
            "canStartPictureInPictureAutomaticallyFromInline"
            " = false", body)
        busy = body[body.index("if isBusy(slot)"):]
        self.assertLess(busy.index("current = nil"),
                        busy.index("retiring = slot"))
        self.assertLess(busy.index("retiring = slot"),
                        busy.index("stopPictureInPicture()"))
        # retiring 逾時再 disarm：重送 stop、不釋放
        self.assertIn("if retiring.retiringTimedOut", body)

    def test_anchor_hosted_suppression(self):
        body = self._body("func anchorHosted() -> ArmResult")
        self.assertIn("if isAutoRearmSuppressed", body)
        suppressed = body[body.index("if isAutoRearmSuppressed"):]
        suppressed = suppressed[:suppressed.index(
            "return armInternal")]
        self.assertIn("return .anchorNotReady", suppressed)
        self.assertNotIn("armInternal(explicit: true)", body)
        self.assertIn(".alreadyActive(generation:", body)
        self.assertIn("teardownArmedSlot(slot)", body)

    def test_warning_and_radar_expiry(self):
        for needle in (
                "warningExpiryInterval: TimeInterval = 1.2",
                "warningThrottleInterval: TimeInterval = 0.1",
                "anchorLossGraceInterval: TimeInterval = 0.3"):
            self.assertIn(needle, self.pip_code, needle)
        body = self._body(
            "func updateWarning(text: String, "
            "level: WarningLevel)")
        # 空字串拒絕：降級過期文案且不刷新警告錨點
        # （空 clear 不得假綠、不得續命舊狀態）。錨點
        # 已改 stampWarningAnchor()（連續時鐘），空分支
        # 不得呼叫它、也不得殘留舊 lastWarningAt 賦值。
        empty_branch = body[body.index("guard !trimmed.isEmpty"):]
        empty_branch = empty_branch[:empty_branch.index(
            "stampWarningAnchor()")]
        self.assertIn("warningLevel = .degraded", empty_branch)
        self.assertIn("warningIsExpired = true", empty_branch)
        self.assertNotIn("stampWarningAnchor", empty_branch)
        self.assertNotIn("lastWarningAt", empty_branch)
        self.assertNotIn("lastWarningAt = Date()", body)
        # 等級變化立即套用、同等級高頻合併尾緣
        self.assertIn("levelChanged || elapsed", body)
        self.assertIn("pendingWarning = (text: text", body)
        radar = self._body("func updateRadar(_ state:")
        # 單調時刻不補章：updatedAtUptime 原樣存入，
        # draw/VO 以 isLiveAt 年齡把關非即時，不洗成
        # 即時。Q5 後 stamped 改 var 以便 nil 時補
        # received/roadExpires 連續錨點——只准 nil 補、
        # 不准覆寫既有錨點或 updatedAtUptime。
        self.assertIn("var stamped = state", radar)
        self.assertNotIn("stamped.updatedAtUptime =", radar)
        self.assertIn("if stamped.receivedContinuous == nil",
                      radar)
        self.assertIn(
            "if stamped.roadExpiresAtContinuous == nil,",
            radar)
        self.assertIn("let at = updatedAtUptime", self.pip_code)
        self.assertIn("current?.callVC.applyRadar(stamped)",
                      radar)
        self.assertIn("retiring?.callVC.applyRadar(stamped)",
                      radar)
        expire = self._body("private func expireWarning()")
        self.assertIn("warningLevel = .degraded", expire)
        self.assertIn("radarState.stale = true", expire)
        self.assertIn("radarState.coverageReady = false",
                      expire)

    def test_event_delivery_generation_filter(self):
        body = self._body(
            "private func shouldDeliver(_ event: Event)")
        # 終局事件（stopped/failed/disarmed）即使 slot 已
        # 釋放仍送達恰一次；非終局舊 generation 事件丟棄
        self.assertIn(
            "case .stopped, .failed, .disarmed:", body)
        self.assertIn(
            "case .willStart, .started, .possibleChanged:",
            body)
        self.assertIn("terminalDeliveryGeneration", body)

    def test_engine_switches_cover_all_cases(self):
        def switch_cases(anchor):
            body = function_block(self.engine_code, anchor)
            return set(re.findall(r"case \.(\w+)", body))
        self.assertEqual(
            switch_cases("private func applyPiPArmResult"),
            set(swift_enum_cases(
                self.pip, "enum PiPControllerArmResult")))
        self.assertEqual(
            switch_cases("private func requestPiPDisarm"),
            set(swift_enum_cases(
                self.pip, "enum PiPControllerDisarmResult")))
        self.assertEqual(
            switch_cases("private func handlePiPEvent"),
            set(swift_enum_cases(self.pip,
                                 "enum Kind: Sendable")))


if __name__ == "__main__":
    unittest.main()
