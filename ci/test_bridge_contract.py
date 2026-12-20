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

解析方式刻意錨定宣告位置（knownTypes 字面量、handle() 本體、
CodingKeys enum、settingEls 表…）而非全文關鍵字掃描，註解裡的範例
不會誤入；JS 先去註解（字串/regex literal 感知）再抽取。抽取器本身
另有合成樣本自測（test_extractor_*），防 regex 腐爛後抽到空集合
假綠——真檔抽取也都有數量下限斷言。
"""
import re
import shutil
import subprocess
import unittest
from html.parser import HTMLParser
from pathlib import Path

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
}
EXPECTED_SETTING_KEYS = {
    "phoneHeightM", "longEdgeFovDeg", "depthScale", "walkSpeed",
    "previewOn", "soundOn", "vibrationOn", "depthOn",
}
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
        node = shutil.which("node")
        if node is None:
            self.skipTest("node 不在 PATH，無法跑 node --check（不假裝通過）")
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
                             "%s 與定版 8 鍵不符" % label)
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
        js_top |= set(re.findall(r'"(\w+)" in p\b', self.js))
        self.assertGreaterEqual(len(top_keys), 40,
                                "WebUIPayload CodingKeys 只抽到 %d 個"
                                % len(top_keys))
        self.assertEqual(top_encoded, top_keys,
                         "WebUIPayload encode() forKey 與 CodingKeys 不符"
                         "（宣告了但沒編碼，JS 永遠讀不到）")
        self.assertEqual(js_top, top_keys,
                         "JS 讀的 p.* 欄位與 Swift 編碼欄位不符"
                         "（JS 讀不存在欄位得 undefined，或 Swift 送了"
                         "JS 從不讀的欄位——兩邊有一邊改名沒跟上）")

        bev_keys, bev_encoded = swift_coding_keys(
            self.bridge_swift, "WebUIPayload.BEV")
        js_bev = set(re.findall(r"\bbevP\.(\w+)", self.js))
        js_bev |= set(re.findall(r"\bp\.bev\.(\w+)", self.js))
        js_bev |= set(re.findall(r'"(\w+)" in bevP\b', self.js))
        self.assertEqual(bev_encoded, bev_keys)
        self.assertEqual(js_bev, bev_keys,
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
             "widthSource", "nearestWidthM",
             "waitingReason", "retryInS", "statusText",
             "segments"],
            "roadAhead DTO 欄位清單漂移：新增欄位須同步"
            "新鮮度全閘與本測試")
        for i, (pos, name) in enumerate(fields):
            seg_end = fields[i + 1][0] \
                if i + 1 < len(fields) else len(dto)
            segment = dto[pos:seg_end]
            self.assertTrue(
                "roadFresh" in segment
                or "roadStatus" in segment,
                "roadAhead DTO 欄位 %s 未以 roadFresh/"
                "roadStatus 把關（過期殘留舊宣稱）" % name)
        # JS 側：waiting 膠囊在 rangeM=6 時可見，過期
        # 降級文案才看得到，不被 rangeM>6 擋住。
        visible = function_block(
            self.js, "function roadStatusVisible(")
        self.assertIn('"waiting"', visible,
                      "JS roadStatusVisible 未含 waiting，"
                      "過期降級膠囊不可見")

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


if __name__ == "__main__":
    unittest.main()
