#!/usr/bin/env python3
"""CI 靜態契約檢查（test gate 的一半；另一半是 ci/test_ci_static.py）。

用法：python3 ci/static_checks.py   （repo 根目錄或任意 cwd 皆可）

不需 Xcode/macOS，ubuntu job 與 macOS job 都跑，archive 前先擋：
- workflow：actions 全部釘 40-hex commit SHA、每 step 有
  timeout-minutes 且總和 <= job timeout、concurrency/PR 不 upload/
  build number 公式、nearly-matches + warnings + tee 失敗把關、
  UIBackgroundModes 恰 [audio, voip] 斷言（Preflight 與產物）、
  dSYM/provenance 產出、Xcode/XcodeGen
  釘版斷言、模型分流（僅雙缺重轉）與 hash 失敗路徑
- project.yml / App/Info.plist：SWIFT_VERSION 恰一處 "5.0"
  （load-bearing，見檔內註解）、Bundle ID、minOS 18.0、
  AppIcon/PrivacyInfo 引用、UIDeviceFamily 兩處恰 [1] 且
  TARGETED_DEVICE_FAMILY 恰兩處（project/target 層）皆 "1"
  （iPhone only，A6：只寫 project 層時交付 IPA 漂移成
  [1,2]、verify_ipa 紅）、UIBackgroundModes 兩處恰
  [audio, voip]（audio 警告音；voip 供視訊通話型 PiP
  浮窗（相機預覽＋警告橫幅）在背景存活；PiP 編入正式
  build、運行時開關預設關，僅使用者開啟 PiP 且裝置支援
  多工相機時才啟用背景續拍/偵測，未開/不支援切背景照樣
  暫停並誠實降級。非通話宣告 voip 上架審核高風險，自用
  側載前提，上架版須移除 voip 並停用浮窗；repo 無
  entitlements 時警告自簽 profile 是否含 multitasking-
  camera-access 為 unknown 待簽名確認、缺失只降級 PiP
  暫停，未驗證不假綠）、
  SWIFT_ACTIVE_COMPILATION_CONDITIONS 不得含 FEATURE_PIP
  （閘門已移除，不得回歸）
- ci/weights.lock.json：恰兩條、https github URL、sha256/size 合法
- ci/requirements-coreml.txt：直接依賴全部 == 釘版（transitive
  未釘/無 hash 是已知殘留，workflow 以 --only-binary=:all: 擋
  sdist 並記錄 pip freeze；見該檔註解，不要假裝已鎖全）
- ci/ExportOptions-*.plist：維持空佔位（簽名管線未啟用）
- ci/PrivacyInfo.xcprivacy 與 AppIcon 1024 PNG 存在且內容正確
  （PrivacyInfo：不追蹤、無 tracking domains；蒐集宣告恰一筆
  PreciseLocation，linked=false、tracking=false、purpose 恰
  [AppFunctionality]——前方車路開啟時座標四捨五入小數 5 位送
  Overpass、不附帳號/裝置 ID；刪宣告/改 linked/tracking/
  purpose/多蒐集一類都紅，不得回退成「不蒐集」假宣告；
  required-reason 恰 UserDefaults CA92.1 + SystemBootTime
  35F9.1 + FileTimestamp C617.1——HotUpdate slotFingerprint
  讀 container 內槽檔 contentModificationDate 組指紋，
  漏宣告上架審查擋，workflow 產物斷言同期望不得鎖舊值）
- 診斷 log 保留契約：WebDiagnostics 7 天 TTL（啟動/log/
  面板/匯出 prune）+ purgeDiagnostics 單一入口逐 store
  回報（快照/記憶體 map/verifyDiag/OSLog 不可刪揭露，
  ContentView 不得繞過直呼 clearAll）、清除按鈕與保留
  期限文案、workflow privacy 期望與本檔一致
- Sources/App 唯讀檢查（不改 Sources/App）：無
  #if/#elseif FEATURE_PIP 閘門殘留（PiP 由運行時開關控制）、
  pipEnabled 型別/預設值/載入預設恰 false（翻預設即紅）、
  multitaskingCameraAccessDesired 預設恰 false、
  isMultitaskingCameraAccessEnabled 禁字面 =true（含跨行/
  括號/!false/Bool(true)），pipEnabled/desired 同禁
  Bool(true) 字面賦值，僅允許 setMultitaskingCameraAccess 路徑
  的變數賦值（= enabled / 跨行 = wantedMultitasking），
  且至少一處變數賦值（功能被拿掉不假綠）、workflow 產物
  斷言 critical framework
  必連結清單含 AVKit（只在 allowlist 允許不算，PiP 靠它）、
  URLSession delegate
  completionHandler 須帶 @Sendable（iOS 18 SDK 簽名；缺了會變
  nearly-matches、delegate 永遠不被呼叫——archive log 把關之外
  再加一層便宜的靜態檢查，錯誤訊息直接指出檔案）
- 熱更新接通契約：WebUI/version.json bundle 標記存在且格式
  正確（恰 {"version": "YYYY.MM.DD-<seq>"}，與包版號同格式、
  seq >= 1，標記日期不得超未來、須與 dist 版號同步相等
  （bundled 三檔 == dist 三檔，標記落後 dist 即紅，v1.42））、
  workflow static gate 實際 run 行含 hotupdate 測試、bridge
  契約測試（ci/test_bridge_contract.py）與 canonical
  向量驗證（python 自檢 + Swift harness；註解裡的字串不算數）、
  公開 dist repo 比對 job（ci/verify_dist_repo.py）存在且不放
  PR gate（push main 後/schedule/dispatch 才跑，見 workflow
  verify-dist-repo job）、
  repo 內無 seed/私鑰檔名且無 44 字元 base64 seed 形狀字串
  （白名單僅殼內公鑰與已知測試公鑰）、hotupdate-dist/ 必須
  存在（已宣告部署至公開 dist repo，缺席即紅，不再是未發布
  warning）且根佈局完整驗證（packs/ 恰一版 = 根版號，與
  hotupdate.py verify-dist 同規則；根 manifest 與 packs/<版號>/
  位元組相同、根三檔 hash 相符、簽章以殼內公鑰驗證、版號
  == bundle 標記（同步，dist 不落後標記）且
  >= minimumPackVersion、minShell <= 現行殼、參數白名單/範圍/
  有效值 gap+ratio 跨參數規則）、dist↔WebUI 同步（根與
  packs/<根版號>/ 三檔逐檔 sha256 等於現行 WebUI 三檔，
  內容漂移即紅；關鍵契約 bridge 圖齡 1200ms、index 深度
  768×768 文案，兩邊一起退回 900/640 亦紅）、
  同步常數交叉比對（hotupdate.py / HotUpdate.swift / project.yml /
  README 託管 URL 與殼版號；road 五鍵 bounds/defaults/gap
  兩端一致、預設遲滯帶 exit-enter>=gap、RoadAhead.Parameters
  五預設第三副本與 HotUpdate defaults 相等且 HotParameters
  接線/衍生公式/bounds 衍生關係（半徑下限-displayRoadM>=14
  等）鎖死；版號同步：py MINIMUM_PACK_VERSION
  == Swift minimumPackVersion、py BUNDLED_PACK_VERSION ==
  WebUI/version.json——常數若改為執行期讀取（讀 version.json /
  解析 Swift 錨點）則改驗讀取證據，兩種形狀都不得靜默漂移）、
  verify_ipa WebUI allowlist 含
  version.json
- 熱更新狀態機 harness（P0-8）：workflow macOS job 以 swiftc
  編 Sources/HotUpdate.swift + ci/webdiagnostics_stub.swift +
  ci/hotupdate_state_check.swift 並實跑（canonical step 同樣
  帶 stub，兩處編譯都不得拿掉 stub）；harness 內容含
  installGate/writeState/confirmHealthy/beginLaunchTrialCheck/
  rollback 案例、隔離 UserDefaults suite、dist 真包 fixture
  動態版號（寫死包版號/碰標準 defaults 域即紅），stub 維持
  Foundation-only 且不進 App target
- verify_model_io.swift：.mlpackage 走 compileModel、含合成推論、
  偵測模型 classLabels 恰為 COCO 80 順序斷言（Detector 載入契約，
  缺了 bundled 標籤錯位會到真機才拒載失明）；verify_models.py
  亦須含等效 COCO_CLASS_LABELS 檢查
- DA3-Small 四顆模型契約（da3_model_contract_errors）：project.yml
  sources / verify_models MODELS+IO_EXPECT / verify_model_io
  expects+恰四顆+非對稱合成圖案/左右方向煙霧 / verify_ipa
  weight-min+allowlist+required / workflow 模型清單+allowlist+
  verify 參數+weight-min env / test_depth_direction 方向測試 /
  Sources/DepthEstimator.swift DA3 後端（504 letterbox/輸入輸出
  契約、相對錨定 isRelativeAnchored+anchorRelativeDepth a>0、
  校準擋 !isRelativeAnchored 三處+相對圖 scaleCalibrated:false），
  任一面漏接 DA3（504x504 -> depth_inv [1,504,504] inverse
  depth）或相對後端被當 metric/可宣稱校準即紅

任一不符印 ::error:: 並 exit 1。檢查本身以 test_ci_static.py
的合成案例驗證不會 false-pass（mode==0、fat Mach-O 等）。
"""
import ast
import base64
import datetime
import hashlib
import importlib.util
import io
import json
import math
import os
import platform
import plistlib
import re
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
errors = []
warnings = []


def err(msg):
    errors.append(msg)


def read(rel):
    p = ROOT / rel
    if not p.is_file():
        err(f"missing file: {rel}")
        return ""
    return p.read_text(encoding="utf-8", errors="replace")


def workflow_lines(yml: str):
    """把 workflow 拆成 (run 執行行, 結構行)。

    P1-6：把關不得是子字串自證——註解裡寫了指令名、或把執行行
    註解掉，舊版 `needle in yml` 都照樣綠。這裡只認真的會被
    GitHub Actions 執行的行：run: 區塊/inline run 的內容（shell
    全行註解剔除）與 run 區塊外的非註解 YAML 行。"""
    run_lines, structural = [], []
    run_indent = None
    for raw in yml.splitlines():
        stripped = raw.strip()
        indent = len(raw) - len(raw.lstrip())
        if run_indent is not None:
            if not stripped:
                continue
            if indent > run_indent:
                if not stripped.startswith("#"):
                    run_lines.append(stripped)
                continue
            run_indent = None
        if stripped.startswith("#"):
            continue
        m = re.match(r"(?:- )?run:\s*(.*)$", stripped)
        if m:
            val = m.group(1).strip()
            if re.fullmatch(r"[|>][+-]?\d*", val):
                run_indent = indent
            elif val:
                run_lines.append(val)
            structural.append(raw)
            continue
        structural.append(raw)
    return run_lines, structural


# ----------------------------------------------------------------
# workflow 執行語意（P0）：光是 run 行出現把關字串不算數——
# `echo "python3 ci/static_checks.py"`、`... || true`、step
# 加 `if: false` 或 `continue-on-error: true`，舊版子字串
# 計數全都照樣綠。以下黑名單這些繞過寫法，並只計「真的會
# 執行且失敗會讓 job 紅」的出現：
# - continue-on-error 非 false 一律紅（job/step 層皆然）；
# - if: 恆假（false/0/no、&& false）一律紅，該 step/job 的
#   run 行不計數；
# - echo/printf 印出把關字串不計數（寫 $GITHUB_OUTPUT/ENV/
#   STEP_SUMMARY 的 echo 是真執行，例外）；
# - `把關 || true`（或 || : / || exit 0 / || echo）吞掉失敗
#   不計數；`false && 把關`、`true || 把關` 永不執行不計數；
# - 行尾註解裡的字串不計數；set +e 原則上紅（後續失敗全
#   吞），唯一例外是 Archive step 的 xcodebuild|tee
#   pipeline：set +e 後緊接該 pipeline、PIPESTATUS 一次
#   抓進陣列、立刻 set -e 恢復（見 effective_run_lines）；
# - 指令型把關須在指令位置（段首，或 python3/swiftc 的
#   參數、$(...) 內），塞進引號字串/賦值不計數。
_COMMAND_NEEDLES = {
    "python3 ci/static_checks.py",
    "python3 ci/test_ci_static.py",
    "python3 ci/test_bridge_contract.py",
    "python3 ci/test_depth_direction.py",
    "python3 ci/verify_dist_repo.py",
    "python3 hotupdate/test_hotupdate.py",
    "python3 ci/verify_ipa.py",
    "python3 ci/shell_changed.py",
    "ci/verify_models.py",
    "ci/verify_model_io.swift",
    "ci/canonical_vector_check.swift",
    "ci/hotupdate_state_check.swift",
    "ci/webdiagnostics_stub.swift",
    # 執行 needle 帶 fixture 參數：編譯行 -o 後的同名路徑
    # 只是產物、不是執行，不得冒充執行把關。
    '"$RUNNER_TEMP/hotupdate_state_check" hotupdate-dist',
    "canonical_test_vectors()",
}
_SWALLOW_SEGMENTS = ("true", ":", "exit 0")


def _is_constant_false(cond: str) -> bool:
    value = cond.strip()
    value = re.sub(r"^\$\{\{\s*|\s*\}\}$", "", value)
    value = value.strip().strip("'\"").lower()
    return value in ("false", "0", "no", "off", "")


def _if_never_runs(cond: str) -> bool:
    if not cond.strip():
        return False
    return _is_constant_false(cond) or bool(
        re.search(r"(?:&&\s*false\b|^\s*false\s*&&)", cond))


def _coe_neutralizes(value: str) -> bool:
    return value.strip().strip("'\"").lower() not in (
        "false", "no", "0", "off", "")


def workflow_steps(yml: str):
    """把 workflow 拆成 step 清單（含所屬 job 的 if/coe）。

    回 (steps, bypass_errors)：step = {job, if, coe, run[]}。
    只認本 repo workflow 的縮排形狀（job 2、step 6、key 8）；
    解析不到的 run 行歸入無名 step 照樣計數，不放行。"""
    steps, errs = [], []
    job, job_if, job_coe = None, "", ""
    cur, run_indent = None, None

    def note_bypass(where, cond, coe):
        if cond and _if_never_runs(cond):
            errs.append(
                f"workflow {where} has never-run if: {cond!r} "
                "(gate step disabled by constant-false if)")
        if coe and _coe_neutralizes(coe):
            errs.append(
                f"workflow {where} has continue-on-error: "
                f"{coe!r} (gate failure would not fail the job)")

    for raw in yml.splitlines():
        stripped = raw.strip()
        indent = len(raw) - len(raw.lstrip())
        if run_indent is not None:
            if not stripped:
                continue
            if indent > run_indent:
                if not stripped.startswith("#") and cur is not None:
                    cur["run"].append(stripped)
                continue
            run_indent = None
        if stripped.startswith("#") or not stripped:
            continue
        m = re.match(r"^  ([a-z][a-z0-9-]*):\s*$", raw)
        if m:
            job, job_if, job_coe, cur = m.group(1), "", "", None
            continue
        m = re.match(r"^      - (.*)$", raw)
        if m:
            cur = {"job": job, "if": job_if, "coe": job_coe,
                   "run": []}
            steps.append(cur)
            stripped = m.group(1).strip()
            indent = 8
            if not stripped:
                continue
        key = re.match(r"(if|continue-on-error):\s*(.*)$", stripped)
        if key and indent == 4:
            if key.group(1) == "if":
                job_if = key.group(2)
            else:
                job_coe = key.group(2)
            note_bypass(f"job {job}", job_if, job_coe)
            continue
        if key and indent == 8 and cur is not None:
            if key.group(1) == "if":
                cur["if"] = key.group(2)
            else:
                cur["coe"] = key.group(2)
            note_bypass(f"step in job {job}",
                        cur["if"], cur["coe"])
            continue
        m = re.match(r"(?:- )?run:\s*(.*)$", stripped)
        if m:
            if cur is None:
                cur = {"job": job, "if": job_if, "coe": job_coe,
                       "run": []}
                steps.append(cur)
            val = m.group(1).strip()
            if re.fullmatch(r"[|>][+-]?\d*", val):
                run_indent = indent
            elif val:
                cur["run"].append(val)
    return steps, errs


def _strip_shell_comment(line: str) -> str:
    quote = None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t;"):
            return line[:i]
    return line


def _shell_segments(line: str):
    """切 shell 段：回 [(段, 前置運算子, 後置運算子), ...]。"""
    parts, ops, buf, quote = [], [], [], None
    i = 0
    while i < len(line):
        ch = line[i]
        if quote:
            buf.append(ch)
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in "'\"":
            quote = ch
            buf.append(ch)
            i += 1
            continue
        two = line[i:i + 2]
        if two in ("&&", "||"):
            parts.append("".join(buf))
            ops.append(two)
            buf = []
            i += 2
            continue
        if ch in ";|":
            parts.append("".join(buf))
            ops.append(ch)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    parts.append("".join(buf))
    return [(part.strip(),
             ops[idx - 1] if idx else None,
             ops[idx] if idx < len(ops) else None)
            for idx, part in enumerate(parts)]


def _segment_executes_needle(seg: str, needle: str) -> bool:
    if needle not in seg:
        return False
    # `! 把關` 反轉 exit code：把關失敗變 step 成功、
    # 成功變失敗，失敗不紅 = 繞過，不計數（舊版把 ! 當
    # 合法前綴剝掉照計）。行尾單 & 背景執行：step 不等
    # 結果、失敗不紅，同樣不計數（&& 已在切段處理，
    # 此處只剩單 &；2>&1 形狀不以 & 結尾，不誤傷）。
    if re.match(r"!\s", seg) or seg.rstrip().endswith("&"):
        return False
    body = re.sub(r"^(?:if|then|else|elif|\()\s+", "", seg)
    body = re.sub(r"^(?:[A-Za-z_][A-Za-z0-9_]*=\S+\s+)+", "",
                  body)
    if re.match(r"(?:echo|printf)\b", body):
        # 寫 GitHub 檔案的 echo 是真執行（shell_changed 輸出）；
        # 純印出把關字串不是。
        return bool(re.search(
            r">>\s*\"?\$GITHUB_(OUTPUT|ENV|STEP_SUMMARY|PATH)",
            seg)) and needle not in _COMMAND_NEEDLES
    if needle in _COMMAND_NEEDLES:
        if body.startswith(needle):
            return True
        if "$(" in body:
            inner = body.split("$(", 1)[1].lstrip()
            if inner.startswith(needle):
                return True
        # 完整指令型 needle 只能在段首（python3 -c "print(
        # 'python3 ci/static_checks.py')" 是印字串不是執行）；
        # 腳本路徑型 needle 可作 python3/swiftc 參數；
        # canonical 向量可在 python3 -c 內呼叫。
        # py_compile 只是編譯檢查，不算執行把關本身。
        if " " in needle:
            return False
        if re.match(r"python3?\s+-m\s+py_compile\b", body):
            return False
        if needle.endswith("()"):
            return bool(re.match(r"python3?\s+-c\s", body)) \
                and needle in body
        return bool(re.match(
            r"(?:python3?|swiftc?|\"\$SWIFTC\"|\$SWIFTC|bash|sh)"
            r"(?:\s|$)",
            body)) and needle in body.split()
    # 子字串型把關：賦值給引號字串（無指令代換）不算執行
    if re.match(r"[A-Za-z_][A-Za-z0-9_]*=[\"']", body) \
            and "$(" not in body and "$((" not in body:
        return False
    return True


def line_executes_needle(line: str, needle: str) -> bool:
    """run 行是否真的執行 needle 且失敗不被吞。"""
    code = _strip_shell_comment(line)
    if needle not in code:
        return False
    segments = _shell_segments(code)
    for idx, (seg, op_before, op_after) in enumerate(segments):
        if not _segment_executes_needle(seg, needle):
            continue
        prev = segments[idx - 1][0] if idx else ""
        nxt = segments[idx + 1][0] if idx + 1 < len(segments) \
            else ""
        if op_before == "&&" and prev == "false":
            continue
        if op_before == "||" and prev == "true":
            continue
        if op_after == "||" and (
                nxt in _SWALLOW_SEGMENTS
                or re.match(r"(?:echo|printf)\b", nxt)):
            continue
        return True
    return False


_PIPESTATUS_CAPTURE = 'PIPE_STATUSES=("${PIPESTATUS[@]}")'
_DISABLE_ERREXIT = re.compile(
    r"set\s+(?:\+[a-z]*e[a-z]*\b|\+o\s+errexit\b)")


def _archive_set_plus_e_ok(run: list, idx: int) -> bool:
    """set +e 唯一合法形狀（Archive xcodebuild|tee）。

    GitHub bash 預設 -e + pipefail 下，pipeline 失敗會在
    PIPESTATUS/warning 掃描前 exit；故只允許：set +e 後
    緊接 xcodebuild ... | tee pipeline（續行算同一條）、
    下一行 PIPESTATUS 一次抓進陣列、再下一行 set -e
    恢復。其餘 set +e（把關指令在關閉 errexit 區間內、
    未恢復、分次讀 PIPESTATUS）一律不合法。"""
    if run[idx].strip() != "set +e":
        return False
    j = idx + 1
    if j >= len(run):
        return False
    command = []
    while j < len(run):
        command.append(run[j].strip())
        j += 1
        if not command[-1].endswith("\\"):
            break
    joined = " ".join(command)
    if not joined.startswith("xcodebuild ") \
            or "| tee " not in joined:
        return False
    if j + 1 >= len(run):
        return False
    if run[j].strip() != _PIPESTATUS_CAPTURE:
        return False
    return bool(re.fullmatch(
        r"set\s+-[a-z]*e[a-z]*(?:\s+pipefail)?",
        run[j + 1].strip()))


def effective_run_lines(yml: str):
    """會真的執行、失敗會紅的 run 行 + 繞過寫法錯誤。"""
    steps, errs = workflow_steps(yml)
    lines = []
    for step in steps:
        if _if_never_runs(step["if"]) \
                or _coe_neutralizes(step["coe"]):
            continue
        run = step["run"]
        lines.extend(run)
        for idx, line in enumerate(run):
            code = _strip_shell_comment(line).strip()
            if _DISABLE_ERREXIT.match(code) \
                    and not _archive_set_plus_e_ok(run, idx):
                errs.append(
                    f"workflow run line disables errexit: "
                    f"{line!r} (only the Archive "
                    "xcodebuild|tee pipeline may use set +e, "
                    "with PIPESTATUS captured once into an "
                    "array and set -e restored immediately; "
                    "gate failures after a bare set +e would "
                    "be swallowed)")
    # PIPESTATUS 只反映上一條 pipeline：分兩次讀
    # (${PIPESTATUS[0]} 後再讀 [1]) 第二個值已被賦值指令
    # 覆寫。全 workflow 恰一次出現且須為一次抓取形狀。
    pipestatus_lines = [
        line for line in lines
        if "PIPESTATUS" in _strip_shell_comment(line)]
    if pipestatus_lines != [_PIPESTATUS_CAPTURE]:
        errs.append(
            f"workflow PIPESTATUS lines={pipestatus_lines!r}, "
            f"expected exactly [{_PIPESTATUS_CAPTURE!r}] "
            "(capture both pipeline statuses once, "
            "immediately after the pipeline; a second "
            "PIPESTATUS read sees the assignment's status)")
    for line in lines:
        if re.match(r"(?:if|while)\s+false\b", line) \
                or re.match(r"false\s*&&", line):
            errs.append(
                f"workflow run line never executes its body: "
                f"{line!r}")
        if "SWIFT_SUPPRESS_WARNINGS" in line \
                or "-suppress-warnings" in line:
            errs.append(
                "workflow run line suppresses Swift warnings; "
                "the warning gate must stay fatal")
    return lines, errs


# 必須出現在實際 run 行的指令/把關（註解不算數）。
# 第27項前半 deferred（A 寄生＋B 防自鎖，2026-12-21）：
# test_road_ahead/test_tracking_filter/test_unknown_wall/
# test_sidewall_imu/test_shared_location 五鏡像已加入本地
# .github/workflows/ios.yml static gate 作文件形狀，但
# 本機 gh 無 workflow scope、該檔未推。2026-12-21 以 gh
# 實讀遠端舊 workflow：僅 53 行 build-only（macos-15、
# push main+dispatch），根本沒跑 static_checks.py、也沒
# 編譯 hotupdate_state_check——寄生 discovery（main 內
# run_test_discovery）在 workflow 可推前只保護本地
# gate，不保護遠端，勿誤宣稱遠端已覆蓋。此處若先列五
# 行為 required/needle，static_checks 一推、遠端舊 yml
# 無此五行必紅自鎖，故暫不列；過渡保護 = discovery
# manifest 對照（刪 test 檔即紅）。退場條件：workflow
# 可推後改單一步驟跑 static_checks（discovery 全跑）
# 或把五行加入本清單與 _COMMAND_NEEDLES，並移除寄生
# discovery 的過渡註記。
WORKFLOW_RUN_REQUIRED = [
    ("python3 ci/static_checks.py", "static checks step"),
    ("python3 ci/test_ci_static.py", "unit test step"),
    ("python3 ci/test_bridge_contract.py",
     "Swift-Web bridge contract tests in static gate"),
    ("python3 ci/test_depth_direction.py",
     "DA3 inverse-depth direction contract tests in static gate"),
    ("python3 ci/verify_dist_repo.py",
     "public dist repo verify + byte-compare job"),
    ("python3 hotupdate/test_hotupdate.py",
     "hotupdate tests in static gate"),
    ("canonical_test_vectors()", "python canonical vector check"),
    ("ci/canonical_vector_check.swift",
     "Swift canonical vector check"),
    ("ci/hotupdate_state_check.swift",
     "Swift hotupdate state machine check compile"),
    ('"$RUNNER_TEMP/hotupdate_state_check" hotupdate-dist',
     "Swift hotupdate state machine check execution"),
    ("ci/webdiagnostics_stub.swift",
     "WebDiagnostics stub in Swift harness compiles"),
    ("python3 ci/verify_ipa.py", "IPA structure step"),
    ("ci/verify_models.py", "model hash verification step"),
    ("ci/verify_model_io.swift", "model I/O + inference step"),
    ("--only-binary=:all:", "pip sdist refusal"),
    ("PIPESTATUS", "tee/pipe failure check"),
    ("nearly matches", "nearly-matches warning gate"),
    ("UIBackgroundModes",
     "UIBackgroundModes [audio, voip] assertion"),
    ("run_number }} * 100 +", "monotonic build number formula"),
    ("run_attempt", "rerun build-number disambiguation"),
    ("SWIFT_VERSION", "Swift version assertion"),
    ("allowlist", "bundle/framework allowlist"),
    ("dSYM", "dSYM preservation"),
    ("provenance", "artifact provenance record"),
    ("hotupdate-dist", "hotupdate-dist seed/private-key scan"),
    ("WebUI/version.json", "bundled version marker assertion"),
    ("python3 ci/shell_changed.py", "shell-change detection for "
     "dist-only macOS-build skip"),
    ("shell_changed", "shell-change gate output"),
]
# 必須出現在非註解結構行的宣告（錨定行首，行尾註解提及不算）。
WORKFLOW_STRUCT_REQUIRED = [
    (r"^\s*concurrency:\s*$", "concurrency guard"),
    (r"^\s*cancel-in-progress:", "PR cancel-in-progress"),
    (r"^\s*if:\s*github\.event_name != 'pull_request'",
     "PR must not upload artifact"),
    (r"^\s*exercise_reconvert:\s*$",
     "reconvert fallback exercise path"),
    (r'^\s*XCODE_VERSION:\s*"', "pinned Xcode"),
    (r'^\s*XCODEGEN_SHA256:\s*"', "pinned XcodeGen hash"),
    (r"^\s*fetch-depth:\s*0\s*$",
     "static gate full-history checkout for change detection"),
    (r"^\s*schedule:\s*$",
     "scheduled public dist repo drift check"),
    (r"^\s*repository:\s*Howard4995/pedestrian-alert-dist\s*$",
     "public dist repo checkout for verify-dist-repo job"),
]


def _job_block(structural, job):
    """取 job 的結構行區塊（2 空格縮排的 job 名到下一個 job）。"""
    out, inside = [], False
    for line in structural:
        m = re.match(r"^  ([a-z][a-z0-9-]*):\s*$", line)
        if m:
            inside = m.group(1) == job
        if inside:
            out.append(line)
    return out


def workflow_timeout_errors(yml: str) -> list:
    """每 job/step 都有 timeout-minutes 且總和 <= job 上限。

    只認結構行（註解掉的 timeout 不算數）且錨定縮排
    （job 層 4 空格、step 層 8 空格，env/with 內的同名
    key 不算）。timeout 全刪、job 層缺席、任一 step 缺席、
    值非正整數、或 step 總和超過 job 上限（後段 step 永遠
    等不到自己的 timeout、job 先被砍且訊息誤導）都紅；
    舊版「一個 timeout 都沒有就跳過」讓全刪假通過。"""
    _, structural = workflow_lines(yml)
    errs = []
    try:
        jobs_at = structural.index("jobs:")
    except ValueError:
        return ["workflow has no jobs: section; timeout "
                "contract cannot be verified"]
    jobs = []
    for line in structural[jobs_at + 1:]:
        m = re.match(r"^  ([a-z][a-z0-9-]*):\s*$", line)
        if m:
            jobs.append((m.group(1), []))
        elif jobs:
            jobs[-1][1].append(line)
    if not jobs:
        return ["workflow jobs: section has no jobs; timeout "
                "contract cannot be verified"]
    for job, block in jobs:
        steps_at = next(
            (i for i, line in enumerate(block)
             if re.match(r"^    steps:\s*$", line)), None)
        if steps_at is None:
            errs.append(f"job {job} has no steps: section; "
                        "timeout contract cannot be verified")
            continue
        job_values = [
            m.group(1) for line in block
            if (m := re.match(
                r"^    timeout-minutes:\s*(\S+)\s*$", line))]
        job_timeout = None
        if len(job_values) != 1 or not job_values[0].isdigit() \
                or int(job_values[0]) <= 0:
            errs.append(
                f"job {job} job-level timeout-minutes="
                f"{job_values}, expected exactly one positive "
                "integer (deleting every timeout must fail, "
                "not skip the check)")
        else:
            job_timeout = int(job_values[0])
        step_blocks = []
        for line in block[steps_at + 1:]:
            if re.match(r"^      - ", line):
                step_blocks.append([line])
            elif step_blocks:
                step_blocks[-1].append(line)
        if not step_blocks:
            errs.append(f"job {job} has no steps")
            continue
        step_timeouts = []
        for step_block in step_blocks:
            values = [
                m.group(1) for line in step_block
                if (m := re.match(
                    r"^        timeout-minutes:\s*(\S+)\s*$",
                    line))]
            if len(values) != 1 or not values[0].isdigit() \
                    or int(values[0]) <= 0:
                name = next(
                    (m.group(1) for line in step_block
                     if (m := re.search(r"name:\s*(.+)", line))),
                    step_block[0].strip()[:60])
                errs.append(
                    f"job {job} step {name!r} timeout-minutes="
                    f"{values}, expected exactly one positive "
                    "integer")
            else:
                step_timeouts.append(int(values[0]))
        if job_timeout is not None \
                and sum(step_timeouts) > job_timeout:
            errs.append(
                f"job {job}: step timeouts sum "
                f"{sum(step_timeouts)} > job timeout "
                f"{job_timeout}")
    return errs



def workflow_anchor_errors(yml: str, requirements_text: str = "") -> list:
    """static-checks 關鍵步驟存在且順序正確（結構化錨點）。

    廉價子集，不做全面 YAML 解析：只認本 repo 縮排形狀，
    擋主要繞過形狀——numpy 沒在 discovery 前裝、setup-node
    缺席/浮動版、REQUIRE_NODE 非全域字面值或 env 間接、
    heredoc 藏指令、numpy 版號 env 間接、|| true 吞安裝
    失敗、關鍵 step if:false/continue-on-error（後兩者
    effective_run_lines 另行報錯，此處順序判定亦不計）。
    順序：checkout < setup-python < setup-node <
    numpy install < static_checks（discovery 在其內）。
    """
    errs = []
    # REQUIRE_NODE 全域 env 字面值恰 "1"（頂層 env 區塊，
    # 縮排 2；job/step 層同名不算全域，${{ }} 間接不算）。
    if not re.search(r'^env:\n(?:  [^\n]*\n)*?  REQUIRE_NODE: "1"\s*$',
                     yml, re.M):
        errs.append(
            "workflow top-level env must set REQUIRE_NODE: \"1\" "
            "literally (node absence must fail mirror tests, "
            "not skip; job/step-level or ${{ }} indirection "
            "does not count as global)")
    # static-checks job 區塊內的錨點位置（非註解行；
    # run 行亦算，structural 會剔 run 故直接掃原文區塊）。
    block, inside = [], False
    for raw in yml.splitlines():
        m = re.match(r"^  ([a-z][a-z0-9-]*):\s*$", raw)
        if m:
            inside = m.group(1) == "static-checks"
        if inside and not raw.strip().startswith("#"):
            block.append(raw)
    if not block:
        return errs + ["workflow missing static-checks job "
                       "(anchor order unverifiable)"]
    def find(pattern):
        for i, line in enumerate(block):
            if re.search(pattern, line):
                return i
        return None
    anchors = [
        ("checkout", r"uses:\s*actions/checkout@[0-9a-f]{40}"),
        ("setup-python", r"uses:\s*actions/setup-python@[0-9a-f]{40}"),
        ("setup-node", r"uses:\s*actions/setup-node@[0-9a-f]{40}"),
        ("numpy install", r"pip install[^\n]*numpy=="),
        ("static_checks", r"python3 ci/static_checks\.py"),
    ]
    positions = {}
    for label, pattern in anchors:
        positions[label] = find(pattern)
        if positions[label] is None:
            errs.append(
                f"workflow static-checks missing anchor {label} "
                f"({pattern!r}); a comment mentioning it does "
                "not count")
    order = [label for label, _ in anchors]
    for earlier, later in zip(order, order[1:]):
        a, b = positions[earlier], positions[later]
        if a is not None and b is not None and a >= b:
            errs.append(
                f"workflow static-checks anchor order: {earlier} "
                f"must come before {later} (numpy/node must be "
                "installed before static_checks discovery runs "
                "the mirror tests)")
    # node-version 釘 exact x.y.z（浮動 22/latest 漂移不算釘版）。
    if not any(re.fullmatch(
            r'\s*node-version:\s*"\d+\.\d+\.\d+"\s*', line)
            for line in block):
        errs.append(
            "workflow setup-node must pin node-version to an "
            "exact x.y.z (floating major/latest drifts)")
    # numpy 版號字面值且與 requirements 釘版一致；env 間接
    # （numpy==$VAR / ${{ }}）不算，|| true 吞失敗不算。
    numpy_lines = [line.strip() for line in block
                   if "pip install" in line and "numpy" in line]
    pinned = None
    m = re.search(r"^numpy==([0-9][^\s#]*)", requirements_text, re.M)
    if m:
        pinned = m.group(1)
    ok_numpy = False
    for line in numpy_lines:
        code = _strip_shell_comment(line)
        vm = re.search(r'"numpy==([0-9][^"]*)"', code)
        if vm and (pinned is None or vm.group(1) == pinned) \
                and line_executes_needle(
                    code, "--only-binary=:all:"):
            ok_numpy = True
    if not ok_numpy:
        errs.append(
            "workflow numpy install must be a literal "
            f"\"numpy=={pinned or '2.3.5'}\" (matching "
            "ci/requirements-coreml.txt) with "
            "--only-binary=:all: and no failure swallowing; "
            "env indirection does not count")
    # heredoc 藏指令：static-checks run 區塊不得用 << 餵
    # shell（錨點掃描看不見 heredoc 內容的執行語意）。
    steps, _ = workflow_steps(yml)
    for step in steps:
        if step["job"] != "static-checks":
            continue
        for line in step["run"]:
            if re.search(r"<<[-~]?\s*['\"]?[A-Za-z_]", line):
                errs.append(
                    "workflow static-checks run line uses a "
                    f"heredoc: {line!r} (gate commands must be "
                    "plain run lines the anchor scan can see)")
    return errs

def workflow_required_errors(yml: str) -> list:
    """workflow 把關完整性（mutation 可測：註解掉執行行必紅）。"""
    errs = []
    _all_run, structural = workflow_lines(yml)
    # 只計真的會執行且失敗會紅的 run 行（echo/|| true/
    # if: false/continue-on-error 繞過寫法另行報錯，見
    # effective_run_lines）。
    run_lines, bypass_errs = effective_run_lines(yml)
    errs.extend(bypass_errs)
    # 部分把關在 static gate 與 macOS preflight 各跑一次：
    # 只剩一處代表其中一層被註解/刪除，同樣要紅（mutation
    # 測試實測：註解 static gate 的 static_checks 行曾被
    # preflight 那行掩蓋）。
    min_counts = {"python3 ci/static_checks.py": 2,
                  "ci/verify_models.py": 2,
                  "ci/verify_model_io.swift": 2,
                  # stub 須同時進 canonical 與狀態機兩處
                  # swiftc 編譯：只剩一處代表另一 harness
                  # 被拿掉 stub（編不過或被一併刪除）。
                  "ci/webdiagnostics_stub.swift": 2}
    for needle, label in WORKFLOW_RUN_REQUIRED:
        found = sum(1 for line in run_lines
                    if line_executes_needle(line, needle))
        if found < min_counts.get(needle, 1):
            errs.append(f"workflow run lines missing {label} "
                        f"({needle!r} x{min_counts.get(needle, 1)}, "
                        f"found {found}); a comment/echo mentioning "
                        "it, or a failure-swallowing form, "
                        "does not count")
    errs.extend(workflow_timeout_errors(yml))
    errs.extend(workflow_anchor_errors(
        yml, read("ci/requirements-coreml.txt")))
    struct_text = "\n".join(structural)
    for pattern, label in WORKFLOW_STRUCT_REQUIRED:
        if not re.search(pattern, struct_text, re.M):
            errs.append(f"workflow missing {label} ({pattern!r})")
    # static gate 必須永遠跑：trigger 不得加 paths filter，否則
    # dist-only push 連 static gate 都跳過（required check 語意
    # 見 ios.yml 註解：把關靠 static-checks，macOS build 才可跳）。
    # trigger 精確錨定（B targeted）：push/PR branches 恰
    # [main]。改 branches-ignore/tags/加 paths 讓 gate
    # 不在 main push/PR 跑 = 繞過；形狀偏離即紅。錨的是
    # 本地新 yml 形狀——遠端舊 yml（53 行 build-only、
    # 無 pull_request/outputs）形狀不符，本檢查在
    # workflow 可推前只保護本地，不得宣稱遠端已錨。
    for trigger in ("push", "pull_request"):
        if not re.search(
                r"^  " + trigger + r":\n    branches: "
                r"\[main\]\s*(?:#.*)?$", struct_text, re.M):
            errs.append(
                f"workflow trigger {trigger} must be exactly "
                "'branches: [main]' (branch/tag/paths "
                "filtering would let the static gate skip "
                "main pushes/PRs)")
    # shell_changed outputs 映射精確錨定：改映射來源
    # （寫死 'false'、指到別的 step）會讓 macOS build
    # 被 fail-open 跳過，子字串 'shell_changed:' 擋不住。
    if not re.search(
            r"^      shell_changed: \$\{\{ steps\.changes\."
            r"outputs\.shell_changed \}\}\s*$",
            struct_text, re.M):
        errs.append(
            "workflow static-checks outputs.shell_changed "
            "must map exactly from steps.changes.outputs."
            "shell_changed (a hard-coded or re-pointed "
            "mapping fail-open skips the macOS build)")
    if re.search(r"^\s*paths(-ignore)?:", struct_text, re.M):
        errs.append("workflow trigger has paths filter; the "
                    "static gate must run on every push/PR "
                    "(skip only the macOS build job, not the gate)")
    # static-checks：獨立 ubuntu job、不依賴 macOS（P0-2：gate
    # 提前且獨立）；unsigned-ipa needs 它且 dist-only 可跳過。
    static_block = _job_block(structural, "static-checks")
    if not static_block:
        errs.append("workflow missing static-checks job")
    else:
        text = "\n".join(static_block)
        if "runs-on: ubuntu" not in text:
            errs.append("static-checks job must run on ubuntu "
                        "(cheap gate before macOS minutes)")
        if re.search(r"^\s*needs:", text, re.M):
            errs.append("static-checks job must not need another "
                        "job (it is the first gate)")
        if "shell_changed:" not in text:
            errs.append("static-checks job must export "
                        "shell_changed output")
    ipa_block = _job_block(structural, "unsigned-ipa")
    if not ipa_block:
        errs.append("workflow missing unsigned-ipa job")
    else:
        text = "\n".join(ipa_block)
        if not re.search(r"^\s*needs:\s*static-checks\s*$",
                         text, re.M):
            errs.append("unsigned-ipa must need static-checks")
        # fail-closed：只有明確 'false' 才跳過 macOS build。
        # == 'true' 在輸出缺席/空值/垃圾值時會 fail-open
        # 跳過 build，故形狀必須恰為 != 'false'。schedule
        # 觸發是公開 dist repo 漂移檢查（verify-dist-repo
        # job），不得順便燒 macOS 分鐘重建 IPA，故另加
        # event_name != 'schedule'；push/PR/dispatch 語意
        # 不變。
        if not re.search(
                r"^    if:\s*needs\.static-checks\.outputs\."
                r"shell_changed\s*!=\s*'false'\s*&&\s*"
                r"github\.event_name\s*!=\s*'schedule'\s*$",
                text, re.M):
            errs.append(
                "unsigned-ipa must be gated on "
                "shell_changed != 'false' && github.event_name "
                "!= 'schedule' (fail-closed: only an explicit "
                "'false' skips the macOS build; missing/empty/"
                "garbage output must still build, never "
                "fail-open skip; the scheduled dist-drift "
                "check must not burn macOS minutes)")
    # 公開 dist repo 比對 job（P0-12）：裝置抓公開 repo 的
    # hotupdate-dist，本機 static gate 驗不到那份。job 必須
    # 存在、checkout 公開 dist repo、且不放 PR gate——PR
    # 尚未 merge、本機 dist 還沒推公開 repo，比對必然紅，
    # 放 PR 只會逼人繞過；post-merge（push main）/schedule/
    # dispatch 跑，紅代表公開 repo 與 main 脫節。
    dist_block = _job_block(structural, "verify-dist-repo")
    if not dist_block:
        errs.append("workflow missing verify-dist-repo job "
                    "(public dist repo would never be compared "
                    "against local hotupdate-dist)")
    else:
        text = "\n".join(dist_block)
        if not re.search(
                r"^    if:\s*github\.event_name\s*!=\s*"
                r"'pull_request'\s*$", text, re.M):
            errs.append(
                "verify-dist-repo must be gated on "
                "github.event_name != 'pull_request' exactly "
                "(post-merge/schedule/dispatch only; on a PR "
                "the local dist is not pushed yet and the "
                "byte-compare would always fail)")
        if not re.search(
                r"^\s*repository:\s*"
                r"Howard4995/pedestrian-alert-dist\s*$",
                text, re.M):
            errs.append(
                "verify-dist-repo must checkout "
                "Howard4995/pedestrian-alert-dist (the repo "
                "devices actually fetch from)")
        if "runs-on: ubuntu" not in text:
            errs.append("verify-dist-repo job must run on "
                        "ubuntu (no Xcode needed)")
    errs.extend(critical_framework_errors(yml))
    return errs


# 產物斷言必連結 framework（PiP 靠 AVKit：只在連結 allowlist
# 允許、卻沒列入 critical 清單時，AVKit 沒連結上 CI 照樣綠，
# PiP 會在真機才爆——故 critical 與 allowlist 兩處都要有）。
CRITICAL_FRAMEWORKS = ["AVFoundation", "AVKit", "ARKit",
                       "CoreLocation", "CoreML",
                       "Vision", "CoreMotion", "CoreHaptics",
                       "WebKit"]


def critical_framework_errors(yml: str) -> list:
    """workflow critical framework 清單檢查（mutation 可測）。

    只認實際 run 行的 `for fw in ...; do` 清單與 allowlist
    case pattern 行（錨定行首的
    /System/Library/Frameworks/<fw>.framework/*）。行尾
    註解、echo/printf、字串賦值裡提及 framework 路徑都
    不算數——舊版子字串比對讓 `# /AVKit.framework/` 註解
    就能滿足 allowlist；if:false step 內同樣不算。"""
    run_lines, _ = effective_run_lines(yml)
    # 先剔行尾註解再比對（註解裡的路徑不是 allowlist），
    # echo/printf 印出的路徑也不是。
    run_lines = [
        code for line in run_lines
        if (code := _strip_shell_comment(line).strip())
        and not re.match(r"(?:echo|printf)\b", code)]
    errs = []
    listed = []
    for line in run_lines:
        m = re.match(r"for fw in ([A-Za-z0-9_ ]+); do$", line)
        if m:
            listed.extend(m.group(1).split())
    for fw in CRITICAL_FRAMEWORKS:
        if fw not in listed:
            errs.append(
                f"workflow critical framework list missing {fw} "
                "(must-linked assertion; allowlist permission "
                "alone does not prove it is linked)")
        if not any(re.fullmatch(
                r"/System/Library/Frameworks/"
                + re.escape(fw)
                + r"\.framework/\*(?:\|\\?|\)\s*;;)?", line)
                for line in run_lines):
            errs.append(
                f"workflow linked-library allowlist missing "
                f"{fw}.framework")
    return errs


def check_workflow():
    yml = read(".github/workflows/ios.yml")
    if not yml:
        return
    _, structural = workflow_lines(yml)
    # actions 釘 SHA（tag 可移動）；只看結構行，註解裡的
    # uses: 不是真的 action。
    for m in re.finditer(r"uses:\s*(\S+)", "\n".join(structural)):
        ref = m.group(1)
        if not re.search(r"@[0-9a-f]{40}$", ref):
            err(f"workflow action not pinned to commit SHA: {ref}")
    # timeout 契約（每 job/step 都有、總和 <= job 上限、
    # 全刪也紅）由 workflow_required_errors 內的
    # workflow_timeout_errors 把關，這裡不重複計。
    for e in workflow_required_errors(yml):
        err(e)
    # 簽名 export 不得啟用（ExportOptions 維持佔位）
    run_lines, _ = workflow_lines(yml)
    if "-export" + "Archive" in "\n".join(run_lines):
        err("workflow uses exportArchive; signing pipeline not approved")
    # shell_changed 判定契約：rename/中文路徑/symlink/.gitignore
    # 不得漏判（邏輯本體由 test_ci_static 合成案例驗證，這裡
    # 擋判定器被換回 --name-only 前綴 grep 的回歸）。
    detector = read("ci/shell_changed.py")
    for needle in ("core.quotepath=false", "--raw", '"-z"',
                   "--find-renames", "--find-copies", "120000",
                   ".git"):
        if needle not in detector:
            err(f"ci/shell_changed.py missing {needle!r} "
                "(rename/non-ASCII/symlink/.gitignore changes "
                "must trigger the macOS build, fail-closed)")
    if "--name-only" in detector:
        err("ci/shell_changed.py uses --name-only; rename "
            "source paths would be invisible to the gate")


# PiP 契約（視訊通話型浮窗、運行時開關預設關、僅使用者
# 開 PiP 且裝置支援才啟用多工相機背景續拍/偵測）：
# 背景模式恰 [audio, voip]，順序亦算數（equals 不用 contains，
# 多一個 location、少了 voip、或順序漂移都紅）。
EXPECTED_BACKGROUND_MODES = ["audio", "voip"]
# iPhone only（A6）：UIDeviceFamily 恰 [1]（1=iPhone、2=iPad），
# project.yml info.properties 與 App/Info.plist 片段逐值一致，
# 且 TARGETED_DEVICE_FAMILY 須 project/target 兩層各明示 "1"
# ——只寫 project 層時交付 IPA 實測 [1,2]，與 workflow 產物
# 斷言及 ci/verify_ipa.py 的 [1] equals 不一致（verify_ipa 紅）。
EXPECTED_DEVICE_FAMILY = [1]
# 多工相機 entitlement（Apple 需核准的受限 entitlement）：
# repo 無 entitlements 檔時 CI 無法驗證自簽 profile，只能
# 明示警告，不得假裝已驗證（見 multitasking_entitlement_
# findings）。
MULTITASKING_CAMERA_ENTITLEMENT = (
    "com.apple.developer.avfoundation."
    "multitasking-camera-access")


def _project_background_modes(project_text: str):
    """project.yml 的 UIBackgroundModes 清單（恰一處才回 list）。

    只認 info.properties 的區塊清單寫法（現行格式）；缺席、
    重複定義、或改成 inline 寫法都回 None 讓呼叫端報錯，
    不猜、不放行。"""
    blocks = re.findall(
        r"^\s*UIBackgroundModes:\s*\n"
        r"((?:[ \t]*-[ \t]*[^\n#]+(?:#[^\n]*)?\n?)+)",
        project_text, re.M)
    if len(blocks) != 1:
        return None
    return [item.strip().strip("\"'").split("#")[0].strip()
            for item in re.findall(r"^[ \t]*-[ \t]*([^\n]+)$",
                                   blocks[0], re.M)]


def background_mode_errors(project_text: str, plist_modes) -> list:
    """Info.plist 與 project.yml 背景模式漂移檢查（mutation
    可測）。voip 供視訊通話型 PiP 浮窗背景存活；多工相機
    僅使用者開 PiP（預設關）且裝置支援時啟用。漂移代表
    宣告與誠實文案/審核前提脫節，必須紅。"""
    errs = []
    if plist_modes != EXPECTED_BACKGROUND_MODES:
        errs.append(
            f"App/Info.plist UIBackgroundModes={plist_modes!r}, "
            f"expected {EXPECTED_BACKGROUND_MODES!r} exactly "
            "(audio=warning sound, voip=video-call-style PiP; "
            "multitasking camera only when the user enables "
            "PiP, default off, and the device supports it)")
    project_modes = _project_background_modes(project_text)
    if project_modes != EXPECTED_BACKGROUND_MODES:
        errs.append(
            f"project.yml UIBackgroundModes={project_modes!r}, "
            f"expected {EXPECTED_BACKGROUND_MODES!r} exactly "
            "once (audio=warning sound, voip=video-call-style "
            "PiP; multitasking camera only when the user "
            "enables PiP, default off, and the device "
            "supports it)")
    return errs


def _project_device_family(project_text: str):
    """project.yml info.properties 的 UIDeviceFamily 清單
    （恰一處才回 list，元素轉 int；同 _project_background_
    modes 只認區塊清單寫法，缺席/重複/inline 回 None）。"""
    blocks = re.findall(
        r"^\s*UIDeviceFamily:\s*\n"
        r"((?:[ \t]*-[ \t]*[^ \n#]+(?:#[^\n]*)?\n?)+)",
        project_text, re.M)
    if len(blocks) != 1:
        return None
    family = []
    for item in re.findall(r"^[ \t]*-[ \t]*([^ \n#]+)",
                           blocks[0], re.M):
        try:
            family.append(int(item.strip("\"'")))
        except ValueError:
            return None
    return family


def device_family_errors(project_text: str, plist_family) -> list:
    """iPhone only 三處一致檢查（mutation 可測，A6）。

    交付 IPA 曾為 UIDeviceFamily=[1,2]、workflow 與
    ci/verify_ipa.py 斷言 [1] 而紅：當時 TARGETED_DEVICE_
    FAMILY 只寫 project 層、info.properties 與 App/Info.plist
    都缺 UIDeviceFamily。故三處全釘：App/Info.plist 片段恰
    [1]、project.yml info.properties 恰一處 [1]、
    TARGETED_DEVICE_FAMILY 恰兩處（project 層 + target 層，
    刪任一處即回歸風險）且值皆 "1"。註解行不算定義。"""
    errs = []
    if plist_family != EXPECTED_DEVICE_FAMILY:
        errs.append(
            f"App/Info.plist UIDeviceFamily={plist_family!r}, "
            f"expected {EXPECTED_DEVICE_FAMILY!r} exactly "
            "(iPhone only; [1, 2] would reintroduce the A6 "
            "IPA/workflow mismatch)")
    project_family = _project_device_family(project_text)
    if project_family != EXPECTED_DEVICE_FAMILY:
        errs.append(
            f"project.yml UIDeviceFamily={project_family!r}, "
            f"expected {EXPECTED_DEVICE_FAMILY!r} exactly once "
            "in info.properties (iPhone only, A6)")
    lines = [line for line in project_text.splitlines()
             if not line.strip().startswith("#")]
    targeted = re.findall(
        r"^\s*TARGETED_DEVICE_FAMILY\s*:\s*\"?([^\"\s#]+)",
        "\n".join(lines), re.M)
    if targeted != ["1", "1"]:
        errs.append(
            f"project.yml TARGETED_DEVICE_FAMILY={targeted!r}, "
            "expected exactly ['1', '1'] (project level + "
            "target level, iPhone only; project-level-only "
            "shipped UIDeviceFamily=[1, 2], A6)")
    return errs


def feature_pip_gate_errors(file_texts: dict) -> list:
    """FEATURE_PIP 閘門回歸檢查（mutation 可測）：PiP 已編入
    正式 build、由運行時開關（預設關）控制，Sources/App
    不得再出現 #if/#elseif FEATURE_PIP 條件編譯閘門——
    閘門回來代表 PiP 程式碼又變成平時不編譯、啟用才爆。"""
    errs = []
    for rel, text in sorted(file_texts.items()):
        for m in re.finditer(
                r"^\s*#\s*(?:if|elseif)\b[^\n]*"
                r"\bFEATURE_PIP\b[^\n]*$",
                text, re.M):
            errs.append(
                f"{rel} reintroduces FEATURE_PIP compile gate: "
                f"{m.group(0).strip()!r} (PiP is compiled into "
                "the normal build and controlled by the "
                "runtime toggle, default off)")
    return errs


def compilation_condition_errors(project_text: str) -> list:
    """project.yml active conditions 不得含 FEATURE_PIP
    （mutation 可測；閘門已移除，定義回來即回歸）。"""
    errs = []
    for m in re.finditer(
            r"SWIFT_ACTIVE_COMPILATION_CONDITIONS:\s*\"([^\"]*)\"",
            project_text):
        if "FEATURE_PIP" in m.group(1):
            errs.append(
                "project.yml defines FEATURE_PIP in "
                "SWIFT_ACTIVE_COMPILATION_CONDITIONS; the "
                "compile gate was removed (PiP is in the "
                "normal build, runtime toggle default off)")
    return errs


def _swift_code_lines(text: str):
    """剔除全行註解後的程式碼行（註解裡的 = false/= true
    不算把關證據，也不可誤紅）。"""
    return [line for line in text.splitlines()
            if not line.strip().startswith("//")]


def pip_default_errors(file_texts: dict) -> list:
    """PiP 預設關 + 多工相機僅使用者開啟才啟用檢查
    （mutation 可測）。

    新契約（視訊通話型 PiP）：背景模式/FEATURE_PIP 把關
    擋不住「把開關預設翻成開」或「無條件開啟多工相機讓
    背景繼續拍」——兩者都會讓 CI 全綠卻破壞誠實邊界
    （預設不浮窗、未開 PiP 切背景偵測/相機照停）。故：
    - pipEnabled 宣告恰一處且型別 Bool、預設值 false；
    - UserDefaults 載入恰一處 `as? Bool ?? false`
      （無紀錄/損壞值一律關），不得 ?? true；
    - 不得有 pipEnabled 字面 = true 賦值（含跨行、
      Bool(true)/Bool(!false) 包裝）或 .toggle() 開啟；
    - multitaskingCameraAccessDesired 宣告恰一處且預設
      false（多工相機意圖預設關），不得字面 = true
      （含 Bool(true) 包裝）；
    - isMultitaskingCameraAccessEnabled 禁字面 = true
      （含跨行賦值、括號 (true)、!false、Bool(true)/
      Bool(!false) 偽裝；Bool(false) 為字面 false、
      Bool(變數) 為變數賦值）；允許
      setMultitaskingCameraAccess 路徑的變數賦值
      （= enabled、跨行 = wantedMultitasking）與字面
      = false（fail-closed），且至少一處變數賦值——
      全拿掉代表視訊型 PiP 背景續拍被靜默移除，不假綠；
      == 比較不算賦值，!變數 反轉賦值不允許（意圖須
      正向傳遞，免反轉後預設變成開）。"""
    errs = []
    decls, loads = [], []
    desired_decls = []
    variable_assignments = 0
    for rel, text in sorted(file_texts.items()):
        # 全行註解剔除後整檔比對，跨行賦值（= 換行 true /
        # = 換行 wantedMultitasking）一併涵蓋。
        code = "\n".join(_swift_code_lines(text))
        decls += [(rel, m.group(0)) for m in re.finditer(
            r"\bvar\s+pipEnabled\b[^\n{]*", code)]
        loads += [(rel, m.group(0)) for m in re.finditer(
            r"\bpipEnabled\s*=[^\n;]*(?:\n[^\n;=]*)?"
            r"\?\?\s*(?:true|false)\b", code)]
        desired_decls += [(rel, m.group(0)) for m in
                          re.finditer(
                              r"\bvar\s+"
                              r"multitaskingCameraAccessDesired\b"
                              r"[^\n{]*", code)]
        for name in ("pipEnabled",
                     "multitaskingCameraAccessDesired"):
            # Bool(true) 包裝同樣是字面 true（舊版只擋裸
            # true/(true)/!false，= Bool(true) 假通過）。
            for m in re.finditer(
                    r"\b" + name + r"\s*=(?!=)\s*(?:\(\s*)*"
                    r"(?:(?:Swift\.)?Bool\s*\(\s*(?:\(\s*)*)?"
                    r"(!\s*false|true)\b", code):
                errs.append(
                    f"{rel} assigns {name} = {m.group(1)} "
                    "in code (PiP/multitasking camera must "
                    "default off and only turn on by user "
                    "action)")
        if re.search(r"\bpipEnabled\s*\.\s*toggle\s*\(",
                     code):
            errs.append(
                f"{rel} toggles pipEnabled in code (PiP "
                "toggle must default off and only turn on "
                "by user action)")
        # 多工相機旗標賦值：先數全部賦值出現次數，再逐一
        # 分類 RHS；無法辨識的 RHS 形狀 fail-closed 報錯，
        # 不讓新寫法繞過字面 true 檢查。
        assignments = list(re.finditer(
            r"\bisMultitaskingCameraAccessEnabled\s*=(?!=)",
            code))
        # Bool(...) 包裝須穿透分類：Bool(true) 是字面 true
        # （舊版把 Bool 當變數名計數、還湊滿變數賦值要求），
        # Bool(false) 是字面 false，Bool(enabled) 是變數。
        classified = list(re.finditer(
            r"\bisMultitaskingCameraAccessEnabled\s*=(?!=)"
            r"\s*(?:\(\s*)*"
            r"(?:(?:Swift\.)?Bool\s*\(\s*(?:\(\s*)*)?"
            r"(!)?\s*"
            r"([A-Za-z_][A-Za-z0-9_]*)", code))
        if len(classified) != len(assignments):
            errs.append(
                f"{rel} assigns "
                "isMultitaskingCameraAccessEnabled with an "
                "unrecognized right-hand side (only a "
                "variable or literal false is allowed; "
                "literal true is banned)")
        for m in classified:
            negated, value = m.group(1), m.group(2)
            if value == "true" or (negated
                                   and value == "false"):
                errs.append(
                    f"{rel} sets "
                    "isMultitaskingCameraAccessEnabled = "
                    f"{'!' if negated else ''}{value} "
                    "(literal true is banned; multitasking "
                    "camera may only follow the user's PiP "
                    "toggle via a variable assignment)")
            elif negated:
                errs.append(
                    f"{rel} sets "
                    "isMultitaskingCameraAccessEnabled = "
                    f"!{value} (negated assignment banned; "
                    "pass the desired state positively)")
            elif value != "false":
                variable_assignments += 1
    good_decl = [d for d in decls if re.search(
        r"\bvar\s+pipEnabled\s*:\s*Bool\s*=\s*false\b",
        "\n".join(_swift_code_lines(
            file_texts[d[0]])))]
    # 上面 good_decl 以整檔比對（宣告可跨行）；宣告筆數
    # 仍須恰一處，兩者分開斷言。
    if len(decls) != 1 or not good_decl:
        errs.append(
            f"pipEnabled declaration must be exactly one "
            f"'var pipEnabled: Bool = false', found "
            f"{decls!r} (flipping the default on must "
            "fail CI)")
    good_load = [ld for ld in loads if re.search(
        r'\bpipEnabled\s*=.*object\(forKey:\s*"pipEnabled"\)'
        r"\s*as\?\s*Bool\s*\?\?\s*false\b", ld[1], re.S)]
    if len(loads) != 1 or len(good_load) != 1:
        errs.append(
            f"pipEnabled load must be exactly one "
            f"'pipEnabled = ...object(forKey: \"pipEnabled\") "
            f"as? Bool ?? false', found {loads!r} (missing/"
            "corrupt record must default off, never ?? true)")
    good_desired = [
        d for d in desired_decls if re.search(
            r"\bvar\s+multitaskingCameraAccessDesired\s*"
            r"(?::\s*Bool\s*)?=\s*false\b",
            "\n".join(_swift_code_lines(file_texts[d[0]])))]
    if len(desired_decls) != 1 or not good_desired:
        errs.append(
            "multitaskingCameraAccessDesired declaration "
            "must be exactly one "
            "'var multitaskingCameraAccessDesired = false', "
            f"found {desired_decls!r} (multitasking camera "
            "intent must default off; only the user's PiP "
            "toggle may turn it on)")
    if variable_assignments == 0:
        errs.append(
            "isMultitaskingCameraAccessEnabled is never "
            "assigned from a variable in code (video-call-"
            "style PiP background continuation would be "
            "silently dead; literal false/comment only "
            "does not count)")
    return errs


def multitasking_entitlement_findings(entitlement_texts: dict,
                                      project_text: str):
    """多工相機 entitlement 缺口檢查（mutation 可測）。

    回 (errors, warnings)。視訊型 PiP 背景續拍需要受限
    entitlement com.apple.developer.avfoundation.
    multitasking-camera-access；repo 目前無 .entitlements
    檔、unsigned IPA 也不含 profile，CI 無法驗證自簽
    profile 是否含此 entitlement——此時必須明示警告：
    是否含該 key=true 為 unknown 待簽名 profile 確認
    （單一真相 PiPCapabilityState.canonicalText，runtime
    讀回為準）；缺失/未啟用只降級 PiP 暫停、不 crash、
    不宣稱背景必續跑，不得假綠宣稱已驗證。repo 之後
    若加入 entitlements 檔卻缺 key 或
    非 true，或 project.yml 引用了不存在的 entitlements
    檔，直接紅。"""
    errs, warns = [], []
    refs = re.findall(
        r"CODE_SIGN_ENTITLEMENTS:\s*\"?([^\s\"#]+)",
        "\n".join(line for line in project_text.splitlines()
                  if not line.strip().startswith("#")))
    basenames = {Path(rel).name for rel in entitlement_texts}
    for ref in refs:
        if Path(ref).name not in basenames:
            errs.append(
                f"project.yml CODE_SIGN_ENTITLEMENTS={ref!r} "
                "but no such .entitlements file in repo "
                "(signing would fail or silently drop the "
                "multitasking-camera-access entitlement)")
    if entitlement_texts:
        for rel, text in sorted(entitlement_texts.items()):
            if not re.search(
                    re.escape(MULTITASKING_CAMERA_ENTITLEMENT)
                    + r"\s*</key>\s*<true\s*/>", text):
                errs.append(
                    f"{rel} does not set "
                    f"{MULTITASKING_CAMERA_ENTITLEMENT}=true "
                    "(multitasking camera cannot enable "
                    "without it; video PiP background "
                    "continuation would silently fail)")
    else:
        warns.append(
            "no .entitlements file in repo; CI cannot "
            "verify the multitasking camera entitlement. "
            "Whether the self-signing provisioning "
            "profile contains "
            f"{MULTITASKING_CAMERA_ENTITLEMENT}=true is "
            "unknown pending signed-profile confirmation "
            "(PiPCapabilityState.canonicalText is the "
            "single source of truth; runtime readback "
            "decides). If absent or not enabled, "
            "isMultitaskingCameraAccessEnabled cannot "
            "take effect and video-call-style PiP only "
            "degrades to pause (no crash, no claim that "
            "background continuation will work). This "
            "is NOT verified by CI (not a pass).")
    return errs, warns


def check_pip_contract():
    project_text = read("project.yml")
    plist_path = ROOT / "App" / "Info.plist"
    plist_modes = None
    plist_family = None
    if plist_path.is_file():
        try:
            plist_dict = plistlib.loads(plist_path.read_bytes())
            plist_modes = plist_dict.get("UIBackgroundModes")
            plist_family = plist_dict.get("UIDeviceFamily")
        except Exception as exc:
            err(f"App/Info.plist unparseable: {exc}")
    else:
        err("missing file: App/Info.plist")
    for e in background_mode_errors(project_text, plist_modes):
        err(e)
    # iPhone only 三處一致（A6）：plist 片段 / info.properties
    # UIDeviceFamily 恰 [1]、TARGETED_DEVICE_FAMILY 兩層皆 "1"。
    for e in device_family_errors(project_text, plist_family):
        err(e)
    file_texts = {}
    for base in ("Sources", "App"):
        for path in sorted((ROOT / base).rglob("*.swift")):
            file_texts[str(path.relative_to(ROOT))] = \
                path.read_text(encoding="utf-8", errors="replace")
    if not file_texts:
        err("no Swift sources found under Sources/App; "
            "FEATURE_PIP gate check would be a false-pass")
    for e in feature_pip_gate_errors(file_texts):
        err(e)
    for e in pip_default_errors(file_texts):
        err(e)
    # entitlement 缺口：repo 無 .entitlements 時警告自簽
    # profile 是否含 multitasking-camera-access 為 unknown
    # 待簽名確認、缺失只降級 PiP 暫停（CI 未驗證、不假
    # 綠）；有檔缺 key/引用不存在的檔則紅。
    entitlement_texts = {
        str(path.relative_to(ROOT)): path.read_text(
            encoding="utf-8", errors="replace")
        for path in sorted(ROOT.rglob("*.entitlements"))
        if ".git" not in path.parts}
    ent_errs, ent_warns = multitasking_entitlement_findings(
        entitlement_texts, project_text)
    for e in ent_errs:
        err(e)
    warnings.extend(ent_warns)


def project_suppression_errors(project_text: str) -> list:
    """warning 致命化不得被 project.yml 抑制（mutation 可測）。

    archive log 的 Swift warning 掃描只看得到 log 裡的
    warning；SWIFT_SUPPRESS_WARNINGS=YES（或 -suppress-
    warnings/-w flag）讓 warning 根本不進 log，掃描假通過。
    故：抑制開關恰一處且必須 NO；未核准的 script phase
    （pre/postBuildScripts 等）與 configFiles（xcconfig 可
    藏抑制設定）一律禁——唯一核准：preBuildScripts 恰一支
    ci/fetch_depthpro2b.sh（DepthPro2-B 模型釘版下載+
    雜湊驗證，109MB 超 GitHub 上限不隨 repo 提交）；
    第二支/改名/其他 script key 一律紅。註解行不算定義。"""
    errs = []
    lines = [line for line in project_text.splitlines()
             if not line.strip().startswith("#")]
    text = "\n".join(lines)
    suppress = re.findall(
        r"^\s*([A-Z_]*SUPPRESS_WARNINGS)\s*:\s*\"?([^\"\s#]+)",
        text, re.M)
    if suppress != [("SWIFT_SUPPRESS_WARNINGS", "NO")]:
        errs.append(
            f"project.yml warning-suppression settings="
            f"{suppress}, expected exactly "
            "[('SWIFT_SUPPRESS_WARNINGS', 'NO')] (suppressing "
            "warnings would blind the archive warning gate)")
    for key in ("postBuildScripts",
                "postCompileScripts", "buildScripts",
                "configFiles"):
        if re.search(r"^\s*" + key + r"\s*:", text, re.M):
            errs.append(
                f"project.yml declares unapproved {key}; script "
                "phases/xcconfig can suppress warnings or alter "
                "the build outside CI review (only approved: "
                "one preBuildScripts fetch_depthpro2b.sh)")
    pre = re.findall(r"^\s*preBuildScripts\s*:", text, re.M)
    scripts = re.findall(r"^\s*script:\s*(.+)$", text, re.M)
    if (pre or scripts) and (len(pre) != 1 or scripts != [
            '/bin/sh "${SRCROOT}/ci/fetch_depthpro2b.sh"']):
        errs.append(
            f"project.yml preBuildScripts={len(pre)} "
            f"scripts={scripts}, expected exactly one approved "
            "fetch_depthpro2b.sh script phase")
    for m in re.finditer(
            r"^\s*(OTHER_SWIFT_FLAGS|WARNING_CFLAGS|"
            r"OTHER_CFLAGS)\s*:\s*(.+)$", text, re.M):
        if "-suppress-warnings" in m.group(2) or re.search(
                r"(?:^|[\s\"'\[])-w(?:[\s\"'\],]|$)",
                m.group(2)):
            errs.append(
                f"project.yml {m.group(1)} suppresses warnings: "
                f"{m.group(2).strip()!r}")
    treat = re.findall(
        r"^\s*SWIFT_TREAT_WARNINGS_AS_ERRORS\s*:\s*\"?([^\"\s#]+)",
        text, re.M)
    if any(v != "YES" for v in treat):
        errs.append(
            f"project.yml SWIFT_TREAT_WARNINGS_AS_ERRORS={treat}"
            ", expected YES if present")
    return errs


def check_project():
    yml = read("project.yml")
    if not yml:
        return
    versions = re.findall(r"SWIFT_VERSION:\s*\"([^\"]+)\"", yml)
    if versions != ["5.0"]:
        err(f"project.yml SWIFT_VERSION={versions}, expected exactly "
            "['5.0'] (Swift 5 language mode is load-bearing)")
    if yml.count("com.howard.pedestrian") < 1:
        err("project.yml missing Bundle ID com.howard.pedestrian")
    if 'IPHONEOS_DEPLOYMENT_TARGET: "18.0"' not in yml:
        err("project.yml IPHONEOS_DEPLOYMENT_TARGET != 18.0")
    for needle in ("ci/Assets.xcassets", "ci/PrivacyInfo.xcprivacy",
                   "ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon",
                   "dwarf-with-dsym"):
        if needle not in yml:
            err(f"project.yml missing {needle}")
    # PiP 無 build-flag 閘門：active conditions 不得定義
    # FEATURE_PIP（PiP 編入正式 build、運行時開關預設關；
    # 背景模式與 #if 殘留由 check_pip_contract 把關）。
    for e in compilation_condition_errors(yml):
        err(e)
    for e in project_suppression_errors(yml):
        err(e)


def check_weights_lock():
    raw = read("ci/weights.lock.json")
    if not raw:
        return
    try:
        lock = json.loads(raw)
    except ValueError as exc:
        err(f"weights.lock.json unparseable: {exc}")
        return
    entries = {k: v for k, v in lock.items() if not k.startswith("_")}
    if set(entries) != {"yolo26n.pt", "yolo26n-depth.pt"}:
        err(f"weights.lock.json entries={sorted(entries)}, expected "
            "exactly yolo26n.pt + yolo26n-depth.pt")
    for name, e in entries.items():
        url = e.get("url", "")
        if not url.startswith(
                "https://github.com/ultralytics/assets/releases/"):
            err(f"weights.lock.json {name} url not pinned GitHub "
                f"release: {url!r}")
        if name not in url:
            err(f"weights.lock.json {name} url does not name the file")
        if not re.fullmatch(r"[0-9a-f]{64}", e.get("sha256", "")):
            err(f"weights.lock.json {name} sha256 malformed")
        if not isinstance(e.get("size"), int) or e["size"] <= 0:
            err(f"weights.lock.json {name} size invalid")


def check_requirements():
    txt = read("ci/requirements-coreml.txt")
    for line in txt.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if not re.fullmatch(r"[A-Za-z0-9_.-]+==[A-Za-z0-9_.+!-]+", line):
            err(f"requirements-coreml.txt unpinned requirement: {line!r}")
    if "--hash" not in txt:
        warnings.append(
            "requirements-coreml.txt has no --hash entries; transitive "
            "deps unpinned (known residual, --only-binary enforced)")


def check_export_options():
    for rel, method in [("ci/ExportOptions-adhoc.plist", "ad-hoc"),
                        ("ci/ExportOptions-testflight.plist",
                         "app-store-connect")]:
        p = ROOT / rel
        if not p.is_file():
            err(f"missing {rel}")
            continue
        d = plistlib.loads(p.read_bytes())
        if d.get("method") != method:
            err(f"{rel} method={d.get('method')!r} != {method!r}")
        if d.get("teamID"):
            err(f"{rel} teamID filled; signing not approved")
        profiles = d.get("provisioningProfiles") or {}
        if set(profiles) != {"com.howard.pedestrian"} \
                or any(profiles.values()):
            err(f"{rel} provisioningProfiles must stay empty "
                "placeholder for com.howard.pedestrian")


# 蒐集宣告恰一筆精確位置（前方車路 RoadAhead：開關預設關，
# 開啟且偵測中座標四捨五入小數 5 位約 1.1m 送 Overpass，
# 不附帳號/裝置 ID、不存軌跡）。Apple 格式：每筆 dict 含
# NSPrivacyCollectedDataType / ...Linked（bool）/
# ...Tracking（bool）/ ...Purposes（字串陣列）。
# linked=false：不與身分連結；tracking=false：非跨 App 追蹤；
# purpose 恰 AppFunctionality。整筆逐值相等才綠——刪宣告
# 回退「不蒐集」、linked/tracking 翻 true、多加 purpose 或
# 多蒐集一類（欄位增減亦然）都紅。
EXPECTED_COLLECTED_DATA_TYPES = [{
    "NSPrivacyCollectedDataType":
        "NSPrivacyCollectedDataTypePreciseLocation",
    "NSPrivacyCollectedDataTypeLinked": False,
    "NSPrivacyCollectedDataTypeTracking": False,
    "NSPrivacyCollectedDataTypePurposes": [
        "NSPrivacyCollectedDataTypePurposeAppFunctionality"],
}]


def privacy_manifest_errors(d: dict) -> list:
    """PrivacyInfo 內容檢查（mutation 可測）。"""
    errs = []
    if d.get("NSPrivacyTracking") is not False:
        errs.append("PrivacyInfo NSPrivacyTracking must be false")
    if d.get("NSPrivacyTrackingDomains") != []:
        errs.append(
            "PrivacyInfo NSPrivacyTrackingDomains must be [] "
            f"(got {d.get('NSPrivacyTrackingDomains')!r}; "
            "no tracking, Overpass is app functionality, "
            "not a tracking domain)")
    collected = d.get("NSPrivacyCollectedDataTypes")
    if collected != EXPECTED_COLLECTED_DATA_TYPES:
        errs.append(
            f"PrivacyInfo collected data types={collected!r} "
            f"!= {EXPECTED_COLLECTED_DATA_TYPES!r} (exactly "
            "one PreciseLocation entry, linked=false, "
            "tracking=false, purposes=[AppFunctionality]; "
            "road-ahead sends 5-decimal coordinates to "
            "Overpass when enabled, so an empty declaration "
            "would be false)")
    accessed = {
        e.get("NSPrivacyAccessedAPIType"): sorted(
            e.get("NSPrivacyAccessedAPITypeReasons") or [])
        for e in d.get("NSPrivacyAccessedAPITypes") or []}
    # FileTimestamp C617.1：HotUpdate slotFingerprint 讀
    # App container 內熱更新槽檔 contentModificationDate
    # （+size/inode）組本機指紋；漏宣告即紅。
    expected = {
        "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
        "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
        "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"]}
    if accessed != expected:
        errs.append(
            f"PrivacyInfo accessed APIs={accessed} != {expected}")
    return errs


def check_privacy_and_icon():
    p = ROOT / "ci/PrivacyInfo.xcprivacy"
    if not p.is_file():
        err("missing ci/PrivacyInfo.xcprivacy")
    else:
        try:
            d = plistlib.loads(p.read_bytes())
        except Exception as exc:
            err(f"PrivacyInfo is not a valid plist: {exc}")
        else:
            for e in privacy_manifest_errors(d):
                err(e)
    icon = ROOT / "ci/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
    contents = ROOT / "ci/Assets.xcassets/AppIcon.appiconset/Contents.json"
    if not icon.is_file() or not contents.is_file():
        err("AppIcon icon-1024.png/Contents.json missing")
        return
    head = icon.read_bytes()[:24]
    if head[:8] != b"\x89PNG\r\n\x1a\n" \
            or struct.unpack(">II", head[16:24]) != (1024, 1024):
        err("AppIcon icon-1024.png is not a 1024x1024 PNG")
    if "icon-1024.png" not in contents.read_text():
        err("AppIcon Contents.json does not reference icon-1024.png")


def check_diagnostics_retention_contract():
    # 診斷 log（含 map 狀態行）保留期限與清除：7 天 TTL
    # 自動清 + 使用者立即清除。清除單一入口已由
    # clearAll 直呼改為 purgeDiagnostics 逐 store 回報
    # （快照/記憶體 map/verifyDiag 各自結果＋OSLog 不可
    # 刪揭露，不假裝全清）；錨點同步新入口並逐項鎖
    # report 欄位與其來源，任一環節被拿掉即紅。needle
    # 只認真程式碼（註解提及不算數）。
    diag = read("Sources/WebDiagnostics.swift")
    for needle in (
            "static let logRetentionSeconds: TimeInterval "
            "= 7 * 24 * 60 * 60",
            "func pruneExpired()",
            "func clearAll()",
            "pruneExpiredLines(now:",
            "savedAtEpoch",
            "deleteSnapshotFile()",
            # purge 逐 store 結果型別與四欄位
            "struct DiagnosticsPurgeReport",
            "var snapshotDeleted: Bool",
            "var memoryMapCleared: Bool",
            "var verifyDiagCleared: Bool",
            "var osLogNote: String",
            # 單一入口：內部走 clearAll 後逐 store 組回報
            "func purgeDiagnostics() "
            "-> DiagnosticsPurgeReport",
            "let deleted = clearAll()",
            "snapshotDeleted: deleted",
            "memoryMapCleared: mapLines.isEmpty",
            "verifyDiagCleared:\n"
            "                HotUpdater"
            ".verifyDiagnosticSummary\n"
            "                    .contains"
            "(\"lastFailure=（尚無）\")",
            "osLogNote: HotUpdater.osLogDisclosure"):
        if not needle_in_code(diag, needle):
            err(f"WebDiagnostics retention contract missing "
                f"{needle!r} (7-day TTL + purgeDiagnostics "
                "per-store report must stay)")
    # prune 須接在啟動還原/log/匯出三路徑（定義 1 處 +
    # 呼叫至少 3 處），只定義不呼叫不算自動清。
    diag_code = _strip_code_comments(diag, keep_strings=False)
    if diag_code.count("pruneExpiredLines(now:") < 4:
        err("WebDiagnostics pruneExpiredLines must be called "
            "from init/log/exportText (definition + >=3 calls)")
    content = read("App/ContentView.swift")
    for needle in ("let report = webDiag.purgeDiagnostics()",
                   "report.snapshotDeleted",
                   "report.memoryMapCleared",
                   "report.verifyDiagCleared",
                   "report.osLogNote",
                   "webDiag.pruneExpired()",
                   "只保留 7 天，逾期自動清除"):
        if not needle_in_code(content, needle):
            err(f"ContentView diagnostics panel missing "
                f"{needle!r} (purgeDiagnostics per-store "
                "result/retention notice)")
    # 不得繞過單一入口直呼 clearAll：逐 store 結果與
    # OSLog 揭露會被跳過、假裝全清。
    if needle_in_code(content, "webDiag.clearAll()"):
        err("ContentView diagnostics panel must clear via "
            "webDiag.purgeDiagnostics() (per-store report), "
            "not webDiag.clearAll() directly")
    # workflow 產物斷言期望須與本檔一致：不得鎖回
    # 「不蒐集」空宣告或漏 FileTimestamp。
    workflow = read(".github/workflows/ios.yml")
    for needle in (
            '"NSPrivacyAccessedAPICategoryFileTimestamp": '
            '["C617.1"]',
            "NSPrivacyCollectedDataTypePreciseLocation"):
        if needle not in workflow:
            err(f"workflow privacy assertion missing {needle!r} "
                "(must match static_checks expectation)")
    if "must be empty (app collects nothing)" in workflow:
        err("workflow privacy assertion still locks empty "
            "NSPrivacyCollectedDataTypes (false declaration; "
            "road-ahead sends coordinates to Overpass)")
    # file-timestamp API 實際使用點與宣告成對：
    # HotUpdate 讀 mtime 就必須有 C617.1 宣告（反之亦然
    # 由 privacy_manifest_errors 精確期望把關）。
    if "contentModificationDateKey" in read(
            "Sources/HotUpdate.swift") and "C617.1" not in read(
            "ci/PrivacyInfo.xcprivacy"):
        err("HotUpdate uses contentModificationDateKey but "
            "PrivacyInfo lacks FileTimestamp C617.1")


def check_sources_readonly():
    # URLSession delegate @Sendable（唯讀檢查，不改 Sources；
    # 修復屬 Sources 代理，CI 在此吵而不是靜默失效）。
    # HotUpdate RedirectGuard＋RoadAhead OverpassTransport
    # 兩處 delegate 都查（後者串流上限/重導向把關，
    # delegate 不被呼叫等於上限全失效）。
    for rel in ("Sources/HotUpdate.swift",
                "Sources/RoadAhead.swift"):
        src = read(rel)
        for m in re.finditer(
                r"func urlSession\([^)]*?completionHandler:\s*"
                r"@escaping\s*(@Sendable\s*)?\(", src, re.S):
            if not m.group(1):
                err(f"{rel} URLSession delegate "
                    "completionHandler missing @Sendable (iOS 18 SDK "
                    "signature; nearly-matches = delegate never called)")
    nav = read("Sources/WebBridge.swift")
    if "WKNavigationDelegate" in nav and "@MainActor @Sendable" not in nav:
        err("Sources/WebBridge.swift navigation delegate missing "
            "@MainActor @Sendable decisionHandler")



# 五顆 bundled 模型（DA3-Small/DepthPro2-B 加入後）：任一面漏接都會
# 造成「打包有模型但沒驗」或「驗了但沒打包」的假綠。
EXPECTED_MODELS = [
    "YOLO26n", "YOLO26nDepth",
    "DepthAnythingV2SmallF16", "DepthAnythingV3Small",
    "DepthPro2B", "DepthPro2S",
]


def da3_model_contract_errors(texts: dict) -> list:
    """DA3/DepthPro2-B/五顆模型跨檔契約（mutation 可測）。

    texts keys: project / verify_models / verify_model_io /
    verify_ipa / workflow / direction_test / depth_estimator。
    檢查每一面都恰接五顆且 DA3/DepthPro2-B 契約（504x504 -> depth_inv
    [1,504,504] inverse depth、weight-min 兩處一致）完整，
    含 DepthEstimator.swift 的 504/相對錨點/校準擋關鍵字
    （code 形狀 needle，註解提及不算數）；workflow run 行
    以 effective_run_lines 判讀。模型檔本身與
    model_hashes.json 不在此驗（verify_models 逐檔比對；
    故意換模型以 --write 重寫 hashes）。"""
    errs = []
    project = texts.get("project", "")
    models_py = texts.get("verify_models", "")
    io_swift = texts.get("verify_model_io", "")
    ipa_py = texts.get("verify_ipa", "")
    workflow = texts.get("workflow", "")
    direction = texts.get("direction_test", "")
    depth_est = texts.get("depth_estimator", "")
    # project.yml：五顆逐檔 sources 條目（type file +
    # buildPhase sources），不多不少。
    pkg_paths = re.findall(
        r"- path: Models/([A-Za-z0-9]+)\.mlpackage", project)
    if pkg_paths != EXPECTED_MODELS:
        errs.append(
            f"project.yml model sources={pkg_paths}, expected "
            f"exactly {EXPECTED_MODELS} (DA3 must be packaged)")
    if 'script: /bin/sh "${SRCROOT}/ci/fetch_depthpro2b.sh"' \
            not in project:
        errs.append(
            "project.yml missing approved DepthPro2-B fetch "
            "preBuildScript (model not in repo; build must "
            "fetch pinned+hash-verified)")
    # verify_models.py：MODELS + IO_EXPECT 恰五顆、DA3/DepthPro2-B 契約。
    for name in EXPECTED_MODELS:
        if models_py.count(f"Models/{name}.mlpackage") < 2:
            errs.append(
                f"verify_models.py must list {name} in both "
                "MODELS and IO_EXPECT")
    for needle, label in [
            ('"image_input": ("image", 504, 504)',
             "DA3 504x504 image input"),
            ('"named_outputs": ["depth_inv"]',
             "DA3 depth_inv named output"),
            ('"exact_shape": [1, 504, 504]',
             "DA3 depth_inv exact shape [1,504,504]"),
            ('"inverse_depth": True',
             "DA3/DepthPro2-B inverse-depth direction flag"),
            ('"image_input": ("image", 512, 384)',
             "DepthPro2-B 512x384 image input"),
            ('"named_outputs": ["inverse_depth"]',
             "DepthPro2-B inverse_depth named output"),
            ('"exact_shape": [1, 384, 512]',
             "DepthPro2-B exact shape [1,384,512]")]:
        if needle not in models_py:
            errs.append(f"verify_models.py missing {label} "
                        f"({needle!r})")
    # verify_model_io.swift：expects 恰五顆 + 恰五顆斷言 +
    # DA3 exactShape/inverseDepth。
    expect_keys = re.findall(
        r'^    "([A-Za-z0-9]+)": Expect\(', io_swift, re.M)
    if expect_keys != EXPECTED_MODELS:
        errs.append(
            f"verify_model_io.swift expects={expect_keys}, "
            f"expected exactly {EXPECTED_MODELS}")
    for needle, label in [
            ("expects.count != 6",
             "exactly-6-models assertion"),
            ("bases.count != 6",
             "exactly-6-paths assertion"),
            ("exactShape: [1, 384, 512]",
             "DepthPro2-B exactShape [1,384,512]"),
            ('namedOutputs: ["inverse_depth"]',
             "DepthPro2-B inverse_depth named output"),
            ("imageWidth: 512, imageHeight: 384",
             "DepthPro2-B 512x384 image input"),
            ("? .cpuOnly : .cpuAndGPU",
             "DepthPro2-B never cpuOnly in verify script"),
            ("exactShape: [1, 504, 504]",
             "DA3 exactShape [1,504,504]"),
            ('namedOutputs: ["depth_inv"]',
             "DA3 depth_inv named output"),
            ("inverseDepth: true",
             "DA3 inverse-depth flag"),
            ("imageWidth: 504, imageHeight: 504",
             "DA3 504x504 image input"),
            # 合成推論方向煙霧：非均勻非對稱圖案 + 左右
            # 均值差異斷言不得退回均勻灰圖/只驗正值。
            ("asymmetricSyntheticPattern",
             "non-uniform asymmetric synthetic pattern"),
            ("checkDepthDirectionSmoke",
             "depth left/right direction smoke assertion"),
            ("leftMean", "direction smoke left mean"),
            ("rightMean", "direction smoke right mean")]:
        if needle not in io_swift:
            errs.append(f"verify_model_io.swift missing {label} "
                        f"({needle!r})")
    # verify_ipa.py：weight-min / allowlist / required 恰五顆。
    for name in EXPECTED_MODELS:
        if ipa_py.count(f'"{name}.mlmodelc"') < 2:
            errs.append(
                f"verify_ipa.py must list {name}.mlmodelc in "
                "MLMODELC_WEIGHT_MIN and APP_TOP_LEVEL_ALLOWED")
        if f'prefix + "{name}.mlmodelc/coremldata.bin"' \
                not in ipa_py:
            errs.append(
                f"verify_ipa.py required entries missing "
                f"{name}.mlmodelc/coremldata.bin")
    # workflow：env weight-min 與 verify_ipa 一致、run 行
    # 模型清單/allowlist/verify 參數接 DA3。
    ipa_min = re.search(
        r'"DepthAnythingV3Small\.mlmodelc":\s*([0-9_]+)',
        ipa_py)
    wf_min = re.search(
        r'DEPTH_ANYTHING_V3_WEIGHT_MIN_BYTES:\s*"(\d+)"',
        workflow)
    if not ipa_min or not wf_min or int(
            ipa_min.group(1).replace("_", "")) != int(
            wf_min.group(1)):
        errs.append(
            "DA3 weight-min mismatch: verify_ipa "
            f"{ipa_min.group(1) if ipa_min else None} vs "
            "workflow DEPTH_ANYTHING_V3_WEIGHT_MIN_BYTES "
            f"{wf_min.group(1) if wf_min else None}")
    run_lines, _ = effective_run_lines(workflow)
    run_text = "\n".join(run_lines)
    for needle, label in [
            ("model_ok Models/DepthAnythingV3Small.mlpackage",
             "workflow DA3 bundled-model presence check"),
            ('mlmodelc_ok "$APP/DepthAnythingV3Small.mlmodelc"',
             "workflow DA3 bundle mlmodelc check"),
            ("DepthAnythingV3Small.mlmodelc|",
             "workflow .app allowlist DA3 entry"),
            ("Models/DepthAnythingV3Small.mlpackage",
             "workflow verify_model_io DA3 mlpackage param"),
            ('"$APP/DepthAnythingV3Small.mlmodelc"',
             "workflow verify_model_io DA3 mlmodelc param"),
            ("model_ok Models/DepthPro2B.mlpackage",
             "workflow DepthPro2-B presence check"),
            ("ci/fetch_depthpro2b.sh",
             "workflow DepthPro2-B pinned fetch"),
            ('mlmodelc_ok "$APP/DepthPro2B.mlmodelc"',
             "workflow DepthPro2-B bundle mlmodelc check"),
            ("DepthPro2B.mlmodelc|",
             "workflow .app allowlist DepthPro2-B entry"),
            ("Models/DepthPro2B.mlpackage",
             "workflow verify_model_io DepthPro2-B param"),
            ('"$APP/DepthPro2B.mlmodelc"',
             "workflow verify_model_io DepthPro2-B mlmodelc")]:
        if needle not in run_text:
            errs.append(f"workflow run lines missing {label} "
                        f"({needle!r})")
    io_runs = [line for line in run_lines
               if "ci/verify_model_io.swift" in line
               and "DepthAnythingV3Small" in line
               and "DepthPro2B" in line]
    if len(io_runs) < 2:
        errs.append(
            "workflow verify_model_io.swift must pass DA3 and "
            "DepthPro2-B in both invocations (pre-archive + "
            f"compiled), found {len(io_runs)}")
    # DepthEstimator.swift（唯讀契約面，不改 Sources）：
    # DA3 後端 504 契約 + 相對錨點 + 校準擋。needle 皆
    # code 形狀，註解提及 DA3/504 不算數；任一被刪改
    # （DA3 被當 metric、504 漂移、相對後端可宣稱校準）
    # 即紅，不等真機拒載/假校準才發現。
    for needle, label in [
            ("case depthAnythingV3Small",
             "DA3 backend case"),
            ("return (504, 504)",
             "DA3 504x504 letterbox target"),
            ("inC.pixelsWide == 504, inC.pixelsHigh == 504",
             "DA3 504x504 image input contract"),
            ("shape.suffix(2).allSatisfy({ $0 == 504 })",
             "DA3 depth_inv trailing dims exactly 504"),
            ("expectedSide: 504",
             "DA3 depth_inv read expectedSide 504"),
            ('resource = "DepthAnythingV3Small"',
             "DA3 bundled resource name"),
            # 相對錨點：DA3 與 V2 同屬相對後端、走地面
            # 幾何仿射錨定且擬合 a>0（方向不可翻）。
            ("case .depthAnythingV2, .depthAnythingV3Small:",
             "DA3 classified relative-anchored with V2"),
            ("anchorRelativeDepth(",
             "relative-depth ground anchoring call"),
            ("guard a > 0,",
             "anchoring fit a>0 direction guard"),
            ("isRelativeAnchored: true",
             "anchored DepthMap relative flag"),
            ("相對深度經地面幾何錨定，非公尺校準，"
             "距離僅供參考",
             "relative-anchored degraded reason text"),
            # 校準擋：相對圖不可宣稱捲尺校準（結構健全性
            # + 相對圖建構 scaleCalibrated:false）。
            ("!isRelativeAnchored || !scaleCalibrated",
             "relative map must not claim calibration "
             "(structural sanity)"),
            ("scaleCalibrated: false",
             "anchored DepthMap scaleCalibrated false"),
            ("!backendSnapshot.isRelativeAnchored",
             "estimate calibration snapshot relative block")]:
        if needle not in depth_est:
            errs.append(
                f"Sources/DepthEstimator.swift missing {label} "
                f"({needle!r}); DA3 504/relative-anchor/"
                "calibration-block contract must not drift")
    # 校準宣稱三入口（isScaleCalibrated getter / setScale /
    # applyScaleSetting）皆須擋相對後端：少一處即有一條
    # 路徑能把錨定洗成捲尺校準。
    calib_blocks = depth_est.count(
        "!backendStorage.isRelativeAnchored")
    if calib_blocks < 3:
        errs.append(
            "Sources/DepthEstimator.swift calibration block "
            f"!backendStorage.isRelativeAnchored found "
            f"{calib_blocks} times, expected >= 3 "
            "(isScaleCalibrated/setScale/applyScaleSetting; "
            "relative DA3/V2 must never claim tape calibration)")
    # 方向測試本體：a>0 斷言與翻轉拒絕不得被刪空。
    for needle, label in [
            ("anchor_fit", "anchoring fit mirror"),
            ("assertGreater(a, 0)", "fit a>0 direction assertion"),
            ("test_metric_depth_direction_rejected",
             "flipped-direction rejection case"),
            ("depth_inv", "depth_inv contract reference")]:
        if needle not in direction:
            errs.append(
                f"ci/test_depth_direction.py missing {label} "
                f"({needle!r})")
    return errs


def check_verify_script():
    swift = read("ci/verify_model_io.swift")
    for needle, label in [
            ("compileModel(at:", "mlpackage compileModel loading"),
            ("syntheticInference", "synthetic inference check"),
            ("isFinite", "finite-output check"),
            ("classLabels", "COCO-80 classLabels order assertion"),
            ("expectedClassLabels", "COCO-80 expected label table"),
            ("singleArrayOutput", "depth any-name single output")]:
        if needle not in swift:
            err(f"verify_model_io.swift missing {label} ({needle!r})")
    # 直接 contentsOf: 原始 url 是 P0 本體，不得回歸
    if "MLModel(contentsOf: url)" in swift:
        err("verify_model_io.swift loads MLModel(contentsOf: url) "
            "directly; .mlpackage must compileModel first")
    models_py = read("ci/verify_models.py")
    for needle, label in [
            ("COCO_CLASS_LABELS", "COCO-80 label table"),
            ("_class_label_errors", "classLabels order check"),
            # --write 後 I/O 未驗 fail-closed，不得退回
            # warning 假綠（雜湊照寫、exit 1）。
            ("model I/O NOT ",
             "--write unverified I/O fail-closed"),
            ("hashes written but model I/O FAILED",
             "--write failed I/O fail-closed")]:
        if needle not in models_py:
            err(f"verify_models.py missing {label} ({needle!r})")
    for e in da3_model_contract_errors({
            "project": read("project.yml"),
            "verify_models": models_py,
            "verify_model_io": swift,
            "verify_ipa": read("ci/verify_ipa.py"),
            "workflow": read(".github/workflows/ios.yml"),
            "direction_test": read(
                "ci/test_depth_direction.py"),
            "depth_estimator": read(
                "Sources/DepthEstimator.swift")}):
        err(e)


def hotupdate_state_harness_errors(harness: str,
                                   stub: str) -> list:
    """P0-8 狀態機 harness/stub 內容契約（mutation 可測）。

    workflow run 行把關只證明 harness 被編譯/執行；案例本體
    被刪空、改碰標準 defaults 域、寫死 dist 版號（換版即假
    紅/假綠）、或 stub 混入 UIKit（CLI 編不過）都必須紅。
    """
    errs = []
    for needle, label in [
            ("installGate(", "installGate cases"),
            ("writeState(", "writeState cases"),
            ("confirmHealthy(", "confirmHealthy cases"),
            ("beginLaunchTrialCheck(",
             "beginLaunchTrialCheck cases"),
            ("rollbackActiveState(", "rollback cases"),
            ("UserDefaults(suiteName:",
             "isolated UserDefaults suite"),
            ("removePersistentDomain",
             "isolated suite cleanup"),
            ("baseDirectoryOverride",
             "temp base directory override"),
            ("hotupdate-dist", "dist real-pack fixture"),
            ("manifest.json", "dynamic dist manifest read"),
            ("slot-complete.json", "slot fixture marker"),
            ("--phase", "subprocess phase cases "
             "(trial one-shot/session suppression)")]:
        if needle not in harness:
            errs.append(
                f"ci/hotupdate_state_check.swift missing "
                f"{label} ({needle!r}); state machine "
                f"contract cases must not be removed")
    if "UserDefaults.standard" in harness:
        errs.append(
            "ci/hotupdate_state_check.swift touches "
            "UserDefaults.standard; cases must use isolated "
            "suites so they cannot pollute/read real state")
    if re.search(r"\d{4}\.\d{2}\.\d{2}-\d+", harness):
        errs.append(
            "ci/hotupdate_state_check.swift hardcodes a "
            "pack version; dist/bundled versions must be "
            "read dynamically from the fixture")
    if "Thread.sleep" in harness or "Task.sleep" in harness:
        errs.append(
            "ci/hotupdate_state_check.swift sleeps; "
            "provisional promotion must be exercised via "
            "trial attempts, not wall-clock waits")
    for needle, label in [
            ("@MainActor", "@MainActor isolation"),
            ("final class WebDiagnostics",
             "WebDiagnostics type"),
            ("static let shared", "shared singleton"),
            ("func log(_", "log(_:) interface")]:
        if needle not in stub:
            errs.append(
                f"ci/webdiagnostics_stub.swift missing "
                f"{label} ({needle!r}); HotUpdate.swift "
                f"links against this exact shape")
    stub_code = "\n".join(
        line.split("//", 1)[0] for line in stub.splitlines())
    for forbidden in ("import UIKit", "import Combine",
                      "ObservableObject"):
        if forbidden in stub_code:
            errs.append(
                f"ci/webdiagnostics_stub.swift contains "
                f"{forbidden!r}; stub must stay "
                f"Foundation-only for CLI swiftc")
    return errs


def check_hotupdate_state_harness():
    harness = read("ci/hotupdate_state_check.swift")
    stub = read("ci/webdiagnostics_stub.swift")
    for e in hotupdate_state_harness_errors(harness, stub):
        err(e)
    # stub 只供 CI harness 連結，絕不進 App target：project
    # 引用 stub 會與真實 WebDiagnostics 重複定義/或取代它。
    if "webdiagnostics_stub" in read("project.yml"):
        err("project.yml references ci/webdiagnostics_stub.swift; "
            "the stub must never enter the app target")
    if "hotupdate_state_check" in read("project.yml"):
        err("project.yml references ci/hotupdate_state_check.swift; "
            "the harness must never enter the app target")
    # 真實 WebDiagnostics 仍須存在（stub 不是取代品）。
    real = read("Sources/WebDiagnostics.swift")
    if "class WebDiagnostics" not in real:
        err("Sources/WebDiagnostics.swift missing "
            "WebDiagnostics class; ci stub is not a replacement")


PACK_VERSION_RE = re.compile(
    r"(\d{4})\.(\d{2})\.(\d{2})-([1-9]\d{0,5})")
SHELL_VERSION_RE = re.compile(
    r"(0|[1-9]\d{0,4})(\.(0|[1-9]\d{0,4})){0,3}")


def pack_version_key(version):
    """YYYY.MM.DD-<seq> 數值鍵 (y,m,d,seq)；格式/曆日不合回 None
    （與 HotUpdate.packVersionKey / hotupdate.py VERSION_RE 同步：
    seq >= 1、無前導零、真實曆日）。"""
    m = PACK_VERSION_RE.fullmatch(version) \
        if isinstance(version, str) else None
    if not m:
        return None
    y, mo, d, seq = (int(x) for x in m.groups())
    try:
        datetime.date(y, mo, d)
    except ValueError:
        return None
    return (y, mo, d, seq)


def shell_version_key(version):
    """殼版號數值鍵（1-4 段、無前導零）；不合回 None。比較時
    以 0 補齊段數（0.1 == 0.1.0），與 client shellVersionParts
    + version(_:isAtLeast:) 同語意。"""
    if not isinstance(version, str) \
            or not SHELL_VERSION_RE.fullmatch(version):
        return None
    return tuple(int(x) for x in version.split("."))


def shell_at_least(a, b) -> bool:
    ka, kb = shell_version_key(a), shell_version_key(b)
    if ka is None or kb is None:
        return False
    n = max(len(ka), len(kb))
    return ka + (0,) * (n - len(ka)) >= kb + (0,) * (n - len(kb))


def bundled_marker_errors(raw: bytes, today=None) -> list:
    """WebUI/version.json bundle 標記契約（WebUILoader 寬容解析
    只讀 version，但 CI 收緊為恰一欄位，防標記漂移）：
    {"version": "YYYY.MM.DD-<seq>"}，真實日期、seq >= 1（與
    HotUpdate.packVersionKey 同格式；內建標記須與 dist 版號
    同步相等——bundled 三檔本就等於 dist 三檔，標記落後
    dist 會讓新殼無謂被同內容熱更新包接管試啟動，v1.42
    起 marker_dist_sync_errors 把關相等，未來新包版號
    須 > 標記才勝出舊殼）。
    P1-7：標記日期不得超未來（容許時區 1 天：以 UTC 今日 +1 為
    上限；2099.01.01-1 之類打錯年份在此紅，不等裝置端拒包），
    也不得早於 2020（client isSanePackVersion 下限）。"""
    errs = []
    if b"\\" in raw:
        errs.append("WebUI/version.json contains a backslash escape")
    def no_dupes(pairs):
        keys = [k for k, _ in pairs]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate keys")
        return dict(pairs)
    try:
        doc = json.loads(raw, object_pairs_hook=no_dupes)
    except ValueError as exc:
        return [f"WebUI/version.json unparseable: {exc}"]
    if not isinstance(doc, dict) or set(doc) != {"version"}:
        return ["WebUI/version.json must contain exactly "
                f"{{'version': ...}}, got {doc!r}"]
    version = doc["version"]
    key = pack_version_key(version)
    if key is None:
        errs.append(
            f"WebUI/version.json version={version!r}, expected "
            "YYYY.MM.DD-<seq> (seq >= 1, real calendar date, "
            "same as pack versions)")
        return errs
    marker_date = datetime.date(key[0], key[1], key[2])
    if today is None:
        today = datetime.datetime.now(datetime.timezone.utc).date()
    if marker_date > today + datetime.timedelta(days=1):
        errs.append(
            f"WebUI/version.json version={version!r} is dated in "
            f"the future (UTC today {today}, +1d timezone "
            "allowance); a future marker blocks every real pack")
    if marker_date < datetime.date(2020, 1, 1):
        errs.append(
            f"WebUI/version.json version={version!r} predates "
            "2020-01-01 (client sane-version floor)")
    return errs


# seed/私鑰檔名（repo 與 hotupdate-dist 共用）：簽章 seed 只准
# 在 repo 外保管，任何此類檔案進版控/發布目錄即視同外洩。
SEED_FILENAME_RE = re.compile(
    r"(seed|private[-_]?key|id_(rsa|ed25519|ecdsa|dsa))"
    r"|\.(pem|key|p12|pfx|p8|cer|crt|der|keystore|jks|"
    r"mobileprovision|provisionprofile)$", re.I)
# 內容特徵（不限副檔名，repo 與 dist 都掃）：改名 cert.bin
# 的 p12、notes.txt 內的 PEM、zip 內的私鑰、__pycache__
# 裡的 seed，舊版檔名+seed 形狀掃描全漏。PEM header 以
# 完整 BEGIN...KEY----- 形狀認（文件/程式提到 PRIVATE KEY
# 字串不誤紅）；DER 以 ASN.1 結構認 PKCS#12（SEQUENCE{
# INTEGER 3, SEQUENCE{OID pkcs7-data...}}) 與 PKCS#8 私鑰
# （SEQUENCE{INTEGER 0, SEQUENCE{OID...}, OCTET STRING})，
# 憑證 DER 首子元素是 SEQUENCE 不誤紅。
PEM_PRIVATE_KEY_RE = re.compile(
    rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----")
PEM_CERTIFICATE_RE = re.compile(
    rb"-----BEGIN (?:[A-Z0-9]+ )*CERTIFICATE-----")
# 以 hex 建構，避免字面值進本檔的 __pycache__ 後自掃誤紅
OPENSSH_KEY_MAGIC = bytes.fromhex(
    "6f70656e7373682d6b65792d763100")
_PKCS7_DATA_OID = bytes.fromhex("06092a864886f70d010701")
# 私鑰內容標記（只掃 hotupdate-dist 發布目錄；repo 內文件/程式
# 提到這些字串是說明不是私鑰，repo 層以檔名+seed 形狀把關）。
PRIVATE_KEY_CONTENT_MARKERS = (
    b"PRIVATE KEY-----",
    b"HOTUPDATE_ED25519_SEED",
    b"seed.b64",
)
# P1-5 seed 形狀：獨立 token、恰 44 字元、尾 '='、base64 解碼
# 恰 32 bytes（Ed25519 seed/public key 的 seed.b64 形狀）。改名
# 成 backup.b64 / 塞進 notes.txt 都認得出。誤報控制：前後不得
# 是 base64 字元或 '='——更長的 base64 字串（圖片 data URI、
# 88 字元簽章）內部片段不會命中；SHA-256 hex（64 字元、無
# '='）不命中。白名單逐一列明（seed_shape_whitelist()）：
#   1. 殼內公鑰 HotUpdater.publicKeyBase64（公開值，本來就該
#      在 repo；由 Swift 常數動態取，輪換公鑰自動跟上）
#   2. hotupdate.py TEST_PUBLIC_KEYS 兩把已知測試公鑰的 base64
#      形狀（RFC 8032/自測向量，公開測試值）
# 除此之外任何同形狀字串一律視同 seed 外洩。殘留（明示）：
# 去掉 '=' padding、urlsafe alphabet、hex 編碼、拆行/拆字串
# 的 seed 認不出——那需要 secret-scanning 服務或 pre-push hook，
# CI 形狀掃描擋的是「整份 seed.b64 被誤複製進 repo」這一類。
SEED_SHAPE_RE = re.compile(
    rb"(?<![A-Za-z0-9+/=])[A-Za-z0-9+/]{43}=(?![A-Za-z0-9+/=])")


def seed_shape_hits(data: bytes, whitelist=frozenset()) -> int:
    """data 內 seed 形狀 token 數（白名單除外）。只回數量，
    絕不回傳 token 本身——若真是 seed，印進 CI log 等於二次
    外洩。"""
    hits = 0
    for m in SEED_SHAPE_RE.finditer(data):
        token = m.group(0)
        if token in whitelist:
            continue
        try:
            decoded = base64.b64decode(token, validate=True)
        except ValueError:
            continue
        if len(decoded) == 32:
            hits += 1
    return hits


def _der_tlv(data: bytes, offset: int):
    """解析一個 DER TLV，回 (tag, content_start, end) 或 None。"""
    if offset + 2 > len(data):
        return None
    tag = data[offset]
    first_len = data[offset + 1]
    pos = offset + 2
    if first_len & 0x80:
        count = first_len & 0x7F
        if count == 0 or count > 4 or pos + count > len(data):
            return None
        length = int.from_bytes(data[pos:pos + count], "big")
        pos += count
    else:
        length = first_len
    if pos + length > len(data):
        return None
    return tag, pos, pos + length


def _der_children(data: bytes, start: int, end: int):
    children, pos = [], start
    while pos < end:
        tlv = _der_tlv(data, pos)
        if tlv is None or tlv[2] > end:
            return None
        children.append((tlv[0], tlv[1], tlv[2]))
        pos = tlv[2]
    return children if pos == end else None


def _der_key_kind(data: bytes):
    """DER 內容辨識：回 'PKCS#12'/'PKCS#8 private key'/None。

    不看副檔名——cert.bin 內的 p12 也認得出。要求外層
    SEQUENCE 恰涵蓋全檔（容尾端空白），避免隨機 binary
    （模型 weight.bin）誤紅。"""
    body = data.rstrip(b" \t\r\n")
    outer = _der_tlv(body, 0)
    if outer is None or outer[0] != 0x30 or outer[2] != len(body):
        return None
    children = _der_children(body, outer[1], outer[2])
    if not children or len(children) < 2:
        return None
    tag, start, end = children[0]
    if tag != 0x02:  # INTEGER；憑證首子元素是 SEQUENCE
        return None
    version = int.from_bytes(body[start:end], "big") \
        if end > start else None
    if version == 3 and children[1][0] == 0x30 and \
            _PKCS7_DATA_OID in body[children[1][1]:children[1][2]]:
        return "PKCS#12"
    if version == 0 and len(children) >= 3 \
            and children[1][0] == 0x30 \
            and children[2][0] == 0x04:
        return "PKCS#8 private key"
    return None


def _secret_content_errors(data: bytes, where: str, whitelist,
                           markers: bool, depth: int = 0) -> list:
    """單一檔案/zip entry 的內容掃描（不限副檔名）。"""
    errs = []
    if PEM_PRIVATE_KEY_RE.search(data):
        errs.append(
            f"{where} contains a PEM private key "
            "(content scan, extension does not matter)")
    if PEM_CERTIFICATE_RE.search(data):
        errs.append(
            f"{where} contains a PEM certificate "
            "(signing assets stay outside the repo)")
    if OPENSSH_KEY_MAGIC in data:
        errs.append(f"{where} contains an OpenSSH private key")
    kind = _der_key_kind(data)
    if kind:
        errs.append(
            f"{where} is a {kind} by content "
            "(renaming a .p12 does not hide it)")
    if markers:
        for marker in PRIVATE_KEY_CONTENT_MARKERS:
            if marker in data:
                errs.append(
                    f"{where} contains private-key "
                    f"marker {marker!r}")
                break
    hits = seed_shape_hits(data, whitelist)
    if hits:
        errs.append(
            f"{where} contains {hits} seed-shaped "
            "token(s) (44-char base64 decoding to 32 bytes, "
            "value redacted); only the shell public key and "
            "known test public keys are whitelisted")
    # zip（以 magic 認，不看副檔名）：掃 entry 清單與內容，
    # 巢狀 zip 遞迴至 depth 3；壞 zip/加密 entry fail-closed。
    if data[:4] in (b"PK\x03\x04", b"PK\x05\x06",
                    b"PK\x07\x08"):
        if depth >= 3:
            errs.append(
                f"{where} nests zip archives deeper than 3; "
                "refusing to trust unscanned content")
            return errs
        try:
            archive = zipfile.ZipFile(io.BytesIO(data))
            infos = archive.infolist()
        except zipfile.BadZipFile:
            errs.append(
                f"{where} has zip magic but is not a readable "
                "zip; refusing to trust unscanned content")
            return errs
        total = 0
        for info in infos:
            name = info.filename
            entry_where = f"{where}!{name}"
            if "__pycache__" in Path(name).parts \
                    or name.endswith(".pyc"):
                errs.append(
                    f"{entry_where} is __pycache__/bytecode "
                    "inside a zip (forbidden)")
                continue
            if SEED_FILENAME_RE.search(Path(name).name):
                errs.append(
                    f"{entry_where} is a seed/private-key "
                    "entry inside a zip")
                continue
            mode = (info.external_attr >> 16) & 0o170000
            if mode == 0o120000:
                errs.append(
                    f"{entry_where} is a symlink entry "
                    "inside a zip (forbidden)")
                continue
            if info.flag_bits & 0x1:
                errs.append(
                    f"{entry_where} is an encrypted zip entry; "
                    "refusing to trust unscanned content")
                continue
            total += info.file_size
            if total > 256 * 1024 * 1024:
                errs.append(
                    f"{where} zip uncompressed size exceeds "
                    "256MB scan cap; refusing unscanned content")
                break
            if info.is_dir():
                continue
            try:
                payload = archive.read(info)
            except Exception:
                errs.append(
                    f"{entry_where} unreadable zip entry; "
                    "refusing to trust unscanned content")
                continue
            errs.extend(_secret_content_errors(
                payload, entry_where, whitelist, markers,
                depth + 1))
    return errs


def _tracked_paths(root: Path):
    """git tracked 路徑集合；非 git 樹/失敗回 None。"""
    if not (root / ".git").exists():
        return None
    try:
        proc = subprocess.run(
            ["git", "-C", str(root), "-c", "core.quotepath=false",
             "ls-files", "-z"],
            capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    return {p.decode("utf-8", errors="replace")
            for p in proc.stdout.split(b"\0") if p}


def _scan_tree_seed_errors(base: Path, whitelist, label: str,
                           markers: bool,
                           exclude_top=frozenset(),
                           forbid_pycache: bool = False) -> list:
    errs = []
    if not base.is_dir():
        return errs
    # __pycache__ 禁止進版控（藏 seed/bytecode 的經典位置）：
    # dist/zip 內出現即紅；repo 以 git tracked 判定（CI
    # py_compile 與本機測試產生的未追蹤 cache 不是外洩，
    # 但內容照掃，seed 藏在裡面一樣紅；被 force-add 進
    # 版控的 cache 則出現即紅）。
    tracked = None if forbid_pycache else _tracked_paths(base)
    for path in sorted(base.rglob("*")):
        if ".git" in path.parts:
            continue
        rel = path.relative_to(base)
        if rel.parts and rel.parts[0] in exclude_top:
            continue
        if path.is_symlink():
            errs.append(
                f"{label} contains symlink {rel} (forbidden: "
                "a symlink can point at seed/key material "
                "outside the scanned tree)")
            continue
        if "__pycache__" in rel.parts or rel.suffix == ".pyc":
            if forbid_pycache or (tracked is not None
                                  and rel.as_posix() in tracked):
                errs.append(
                    f"{label} contains __pycache__/bytecode "
                    f"{rel} (forbidden in version control; "
                    "bytecode can hide a seed from text scans)")
                if path.is_dir():
                    continue
        if not path.is_file():
            continue
        if SEED_FILENAME_RE.search(path.name):
            errs.append(
                f"{label} contains seed/private-key file: {rel} "
                "(seed lives outside the repo; a committed seed "
                "is a leaked seed)")
            continue
        errs.extend(_secret_content_errors(
            path.read_bytes(), f"{label} file {rel}",
            whitelist, markers))
    return errs


def repo_seed_errors(root: Path, whitelist=frozenset()) -> list:
    """repo 全樹（hotupdate-dist 除外，另由 dist 掃描負責以免
    重複報錯）：檔名 + 內容特徵（PEM/DER/zip/seed 形狀，
    不限副檔名）+ symlink/__pycache__ 禁止。"""
    return _scan_tree_seed_errors(
        root, whitelist, "repo", markers=False,
        exclude_top=frozenset({"hotupdate-dist"}))


def hotupdate_dist_errors(base: Path,
                          whitelist=frozenset()) -> list:
    """hotupdate-dist/ 發布目錄不得含 seed/私鑰：檔名、內容
    標記、內容特徵、seed 形狀全掃，__pycache__/symlink
    出現即紅。目錄不存在直接紅——dist 已宣告部署至公開
    repo（Howard4995/pedestrian-alert-dist），缺席代表發布
    目錄被刪/沒推，裝置抓的根佈局無從驗證，不再是未發布
    狀態的空清單；佈局/簽章驗證在 dist_layout_errors。"""
    if not base.is_dir():
        return [f"hotupdate-dist absent at {base}; dist is "
                "declared deployed to the public dist repo and "
                "must exist in this repo (missing dist = "
                "nothing to verify against what devices fetch)"]
    return _scan_tree_seed_errors(
        base, whitelist, "hotupdate-dist", markers=True,
        forbid_pycache=True)


# ----------------------------------------------------------------
# 同步常數交叉比對（P1-12）：同一常數在 hotupdate.py、
# HotUpdate.swift、project.yml、README 各寫一份，單邊改版
# 以前 CI 全綠、裝置端才拒包/抓錯 URL。這裡機器可讀地全比。
def _swift_string_const(text, name):
    m = re.search(r"static let " + name + r'\s*=\s*\n?\s*"([^"]*)"',
                  text)
    return m.group(1) if m else None


def _swift_block(text, name):
    m = re.search(r"static let " + name + r"[^=]*=\s*\[(.*?)\n\s*\]",
                  text, re.S)
    return m.group(1) if m else None


def parse_swift_constants(text: str) -> dict:
    out = {
        "public_key": _swift_string_const(text, "publicKeyBase64"),
        "minimum_pack": _swift_string_const(
            text, "minimumPackVersion"),
        "manifest_url": _swift_string_const(
            text, "defaultManifestURLString"),
    }
    bounds_block = _swift_block(text, "parameterBounds") or ""
    out["parameter_bounds"] = {
        k: (float(lo), float(hi)) for k, lo, hi in re.findall(
            r'"(\w+)":\s*([0-9.]+)\.\.\.([0-9.]+)', bounds_block)}
    defaults_block = _swift_block(text, "parameterDefaults") or ""
    out["parameter_defaults"] = {
        k: float(v) for k, v in re.findall(
            r'"(\w+)":\s*([0-9.]+)', defaults_block)}
    ui_block = _swift_block(text, "uiResourcePaths") or ""
    out["ui_paths"] = set(re.findall(r'"([^"]+)"', ui_block))
    gap = re.search(
        r"static let minimumCautionDangerGapSeconds\s*=\s*([0-9.]+)",
        text)
    out["min_ttc_gap"] = float(gap.group(1)) if gap else None
    ratio = re.search(
        r"static let minimumCautionDangerRatio\s*=\s*([0-9.]+)",
        text)
    out["min_ttc_ratio"] = float(ratio.group(1)) if ratio else None
    road_gap = re.search(
        r"static let minimumRoadExitEnterGapM\s*=\s*([0-9.]+)",
        text)
    out["min_road_gap"] = (float(road_gap.group(1))
                           if road_gap else None)
    ext_block = _swift_block(text, "allowedExtensions") or ""
    out["allowed_extensions"] = set(
        re.findall(r'"([^"]+)"', ext_block))
    return out


def parse_py_constants(text: str) -> dict:
    """以 AST 取 hotupdate.py 模組層常數（不 import：簽發工具
    改版中/有副作用時 CI 仍能比對字面值；語法壞了直接報錯）。"""
    tree = ast.parse(text)
    wanted = {"PARAMETER_BOUNDS", "PARAMETER_DEFAULTS",
              "ALLOWED_EXTENSIONS", "UI_RESOURCE_PATHS",
              "CURRENT_SHELL_VERSION", "TEST_PUBLIC_KEYS",
              "MIN_TTC_GAP_SECONDS", "MIN_CAUTION_DANGER_RATIO",
              "MIN_ROAD_EXIT_ENTER_GAP_M",
              "MINIMUM_PACK_VERSION", "BUNDLED_PACK_VERSION"}
    out = {}
    for node in tree.body:
        if not isinstance(node, ast.Assign) or len(node.targets) != 1:
            continue
        target = node.targets[0]
        if not isinstance(target, ast.Name) or target.id not in wanted:
            continue
        if target.id == "TEST_PUBLIC_KEYS":
            keys = set()
            for elt in getattr(node.value, "elts", []):
                # bytes.fromhex("..." "...") 隱含串接已由 parser 合併
                if isinstance(elt, ast.Call) and elt.args and \
                        isinstance(elt.args[0], ast.Constant):
                    keys.add(bytes.fromhex(elt.args[0].value))
            out["test_public_keys"] = keys
            continue
        try:
            out[target.id.lower()] = ast.literal_eval(node.value)
        except ValueError:
            out[target.id.lower()] = None
    return out


def seed_shape_whitelist(swift_consts, py_consts) -> frozenset:
    """seed 形狀白名單（逐一列明見 SEED_SHAPE_RE 註解）。"""
    allowed = set()
    pub = (swift_consts or {}).get("public_key")
    if pub:
        allowed.add(pub.encode())
    for key in (py_consts or {}).get("test_public_keys") or ():
        allowed.add(base64.b64encode(key))
    return frozenset(allowed)


# road 五鍵：HotUpdate parameterDefaults 鍵 -> RoadAhead
# Parameters 第三副本常數名（HotParameters 預設全取
# Parameters，見下方接線檢查）。
ROAD_DEFAULT_PARAMETERS = {
    "roadQueryRadiusM": "queryRadiusM",
    "roadEnterM": "roadEnterM",
    "roadExitM": "roadExitM",
    "roadHoldS": "roadHoldS",
    "roadQueryMinIntervalS": "queryMinIntervalS",
}
# 衍生關係用到的 RoadAhead.Parameters 常數（預設副本與
# bounds 關係的另一端）：缺席/重複定義都 fail-closed。
ROAD_DERIVED_PARAMETERS = (
    "displayRoadM", "freshnessWindowS",
    "queryMinIntervalFloorS", "cacheValidRadiusM",
    "cacheValidEnterRadiusM", "queryMoveTriggerM",
    "queryMoveTriggerMaxM", "stationaryMoveTriggerM",
    "keepRadiusM",
)


def _road_ahead_sync_errors(road_ahead_text, swift):
    """RoadAhead.swift 第三副本 + 衍生關係檢查（mutation 可測）。

    road 五預設在 HotUpdate.parameterDefaults、hotupdate.py
    PARAMETER_DEFAULTS 之外，RoadAhead.Parameters 還有一份
    （HotParameters.defaults 實際消費的那份）：只比前兩端時
    第三份單邊漂移 CI 全綠、bundled/無包行為與簽發端認知
    脫節。故五值逐一相等、HotParameters 五欄預設接線須恰
    `= Parameters.<同名>`（改字面值繞過第三副本同樣紅）、
    HotParameters 衍生公式形狀釘死（空間有效半徑=半徑-
    displayRoadM 等，公式改掉靜態副本還在也會紅），且
    Parameters 靜態衍生副本與預設推導值相等、bounds 與
    displayRoadM/freshnessWindowS/queryMinIntervalFloorS
    的關係成立（半徑下限-displayRoadM>=14、enter 上限<=
    displayRoadM、hold 上限<freshnessWindowS、查詢間隔
    下限>=queryMinIntervalFloorS；兩端 bounds 一起改壞
    也擋）。註解/字串內的同名文字不算證據。"""
    if not road_ahead_text:
        return ["RoadAhead.swift text missing; road default "
                "third copy (RoadAhead.Parameters) sync "
                "unverifiable (fail-closed)"]
    code = _strip_code_comments(road_ahead_text,
                                keep_strings=False)
    errs = []
    values = {}
    for name in (list(ROAD_DEFAULT_PARAMETERS.values())
                 + list(ROAD_DERIVED_PARAMETERS)):
        found = re.findall(
            r"\bstatic\s+let\s+" + name
            + r"\s*=\s*([0-9][0-9_]*(?:\.[0-9]+)?)\b", code)
        if len(found) != 1:
            errs.append(
                f"RoadAhead.Parameters.{name} defined "
                f"{len(found)} times as a numeric literal, "
                "expected exactly 1 (road default/derived "
                "sync cannot be verified otherwise)")
            values[name] = None
        else:
            values[name] = float(found[0].replace("_", ""))
    defaults = swift["parameter_defaults"]
    for key, name in ROAD_DEFAULT_PARAMETERS.items():
        if values[name] is None \
                or defaults.get(key) is None \
                or abs(values[name] - defaults[key]) > 1e-9:
            errs.append(
                f"road default third-copy drift: "
                f"RoadAhead.Parameters.{name}={values[name]} "
                f"!= HotUpdate.swift parameterDefaults "
                f"{key}={defaults.get(key)}")
    # HotParameters 接線 + 衍生公式（去空白後逐字比對；
    # 形狀改寫須同步改這裡，不靜默放行新公式）。
    compact = re.sub(r"\s+", "", code)
    wiring = [
        "varqueryRadiusM:Double=Parameters.queryRadiusM",
        "varroadEnterM:Double=Parameters.roadEnterM",
        "varroadExitM:Double=Parameters.roadExitM",
        "varroadHoldS:Double=Parameters.roadHoldS",
        "varqueryMinIntervalS:Double="
        "Parameters.queryMinIntervalS",
        "varcacheValidRadiusM:Double{"
        "queryRadiusM-Parameters.displayRoadM}",
        "varcacheValidEnterRadiusM:Double{"
        "cacheValidRadiusM-2}",
        "varqueryMoveTriggerM:Double{"
        "min(Parameters.queryMoveTriggerM,"
        "cacheValidRadiusM-5)}",
        "varqueryMoveTriggerMaxM:Double{"
        "cacheValidRadiusM-2}",
        "varstationaryMoveTriggerM:Double{"
        "cacheValidRadiusM+5}",
        "varkeepRadiusM:Double{queryRadiusM*2}",
    ]
    for needle in wiring:
        if needle not in compact:
            errs.append(
                f"RoadAhead.HotParameters wiring/formula "
                f"missing {needle!r} (defaults must come "
                "from Parameters and derived values from "
                "queryRadiusM; a literal/formula change "
                "bypasses the third-copy sync)")
    # 靜態衍生副本 == 預設推導值（任一端缺席已在上面紅，
    # 這裡只在可比時判，避免重複洗版）。
    def derived(name, expected, label):
        if values.get(name) is not None \
                and expected is not None \
                and abs(values[name] - expected) > 1e-9:
            errs.append(
                f"RoadAhead.Parameters.{name}="
                f"{values[name]} != {label} ({expected}) "
                "(derived road constant drift)")

    radius = values.get("queryRadiusM")
    display = values.get("displayRoadM")
    valid = (radius - display
             if radius is not None and display is not None
             else None)
    derived("cacheValidRadiusM", valid,
            "queryRadiusM - displayRoadM")
    derived("cacheValidEnterRadiusM",
            valid - 2 if valid is not None else None,
            "cacheValidRadiusM - 2")
    derived("queryMoveTriggerM",
            valid - 5 if valid is not None else None,
            "cacheValidRadiusM - 5 at the default radius")
    derived("queryMoveTriggerMaxM",
            valid - 2 if valid is not None else None,
            "cacheValidRadiusM - 2")
    derived("stationaryMoveTriggerM",
            valid + 5 if valid is not None else None,
            "cacheValidRadiusM + 5")
    derived("keepRadiusM",
            radius * 2 if radius is not None else None,
            "2 * queryRadiusM")
    # bounds 衍生關係：bounds 兩端一起改（py 同步跟上）也
    # 不能破壞覆蓋/新鮮度/防 429 前提。
    bounds = swift["parameter_bounds"]

    def bound(key):
        return bounds.get(key)

    checks = []
    if bound("roadQueryRadiusM") and display is not None:
        checks.append((
            bound("roadQueryRadiusM")[0] - display >= 14 - 1e-9,
            f"roadQueryRadiusM lower bound "
            f"{bound('roadQueryRadiusM')[0]} - displayRoadM "
            f"{display} < 14 (spatial valid radius at the "
            "minimum query radius must stay >= 14m)"))
    if bound("roadEnterM") and display is not None:
        checks.append((
            bound("roadEnterM")[1] <= display + 1e-9,
            f"roadEnterM upper bound {bound('roadEnterM')[1]} "
            f"> displayRoadM {display} (enter must stay "
            "within the displayed range)"))
    freshness = values.get("freshnessWindowS")
    if bound("roadHoldS") and freshness is not None:
        checks.append((
            bound("roadHoldS")[1] < freshness - 1e-9,
            f"roadHoldS upper bound {bound('roadHoldS')[1]} "
            f">= freshnessWindowS {freshness} (hold must "
            "expire inside the freshness window)"))
    floor = values.get("queryMinIntervalFloorS")
    if bound("roadQueryMinIntervalS") and floor is not None:
        checks.append((
            bound("roadQueryMinIntervalS")[0] >= floor - 1e-9,
            f"roadQueryMinIntervalS lower bound "
            f"{bound('roadQueryMinIntervalS')[0]} < "
            f"queryMinIntervalFloorS {floor} (anti-429 "
            "query interval floor)"))
    for key in ROAD_DEFAULT_PARAMETERS:
        if bound(key) is None:
            errs.append(
                f"HotUpdate.swift parameterBounds missing "
                f"{key}; road derived-bound relations "
                "unverifiable (fail-closed)")
    errs.extend(msg for ok, msg in checks if not ok)
    return errs


def sync_constant_errors(swift_text, py_text, project_text,
                         readme_text, hotupdate_readme_text,
                         bundled_version=None,
                         road_ahead_text=None):
    """回 (errors, consts)：consts 供 dist 佈局驗證重用。

    bundled_version 是 WebUI/version.json 的版號（呼叫端解析
    後傳入），供 py BUNDLED_PACK_VERSION 同步比對；標記缺席/
    格式壞時呼叫端傳 None，這裡 fail-closed 報錯，不靜默跳過
    版號同步（標記本身的錯誤另由 bundled_marker_errors 報）。
    road_ahead_text 是 Sources/RoadAhead.swift 全文，供 road
    五預設第三副本/衍生關係比對；缺席同樣 fail-closed。"""
    errs = []
    swift = parse_swift_constants(swift_text)
    try:
        py = parse_py_constants(py_text)
    except SyntaxError as exc:
        return [f"hotupdate/hotupdate.py unparseable: {exc}"], {}
    marketing = re.findall(
        r'^\s*MARKETING_VERSION:\s*"([^"]+)"', project_text, re.M)
    consts = {
        "public_key": swift["public_key"],
        "minimum_pack": swift["minimum_pack"],
        "manifest_url": swift["manifest_url"],
        "parameter_bounds": swift["parameter_bounds"],
        "parameter_defaults": swift["parameter_defaults"],
        "ui_paths": swift["ui_paths"],
        "min_ttc_gap": swift.get("min_ttc_gap"),
        "min_ttc_ratio": swift.get("min_ttc_ratio"),
        "min_road_gap": swift.get("min_road_gap"),
        "shell_version": marketing[0] if len(marketing) == 1
        else None,
    }
    # 公鑰：恰一處字面值（Swift）、canonical base64 32 bytes、
    # 不是已知測試公鑰；dist 簽章驗證再把它與發布包綁定。
    pub = swift["public_key"]
    if not pub:
        errs.append("HotUpdate.swift publicKeyBase64 not found")
    else:
        try:
            raw = base64.b64decode(pub, validate=True)
            if len(raw) != 32 or base64.b64encode(raw).decode() != pub:
                errs.append("HotUpdate.swift publicKeyBase64 is "
                            "not canonical base64 of 32 bytes")
            elif raw in (py.get("test_public_keys") or set()):
                errs.append("HotUpdate.swift publicKeyBase64 is a "
                            "known TEST public key; never ship it")
        except ValueError:
            errs.append("HotUpdate.swift publicKeyBase64 is not "
                        "valid base64")
    # 殼版號：project.yml 恰一處 == hotupdate.py
    # CURRENT_SHELL_VERSION == README 釘版字串。
    if len(marketing) != 1:
        errs.append(f"project.yml MARKETING_VERSION defined "
                    f"{len(marketing)} times, expected exactly 1")
    elif shell_version_key(marketing[0]) is None:
        errs.append(f"project.yml MARKETING_VERSION="
                    f"{marketing[0]!r} malformed")
    if py.get("current_shell_version") != consts["shell_version"]:
        errs.append(
            f"hotupdate.py CURRENT_SHELL_VERSION="
            f"{py.get('current_shell_version')!r} != project.yml "
            f"MARKETING_VERSION={consts['shell_version']!r}")
    if consts["shell_version"] and \
            f"MARKETING_VERSION {consts['shell_version']}" \
            not in readme_text:
        errs.append("README.md pinned MARKETING_VERSION does not "
                    f"match {consts['shell_version']!r}")
    # 參數白名單/上下限：py == Swift（逐鍵逐界）。
    py_bounds = {k: tuple(v) for k, v in
                 (py.get("parameter_bounds") or {}).items()}
    if py_bounds != swift["parameter_bounds"]:
        errs.append(f"parameter bounds drift: hotupdate.py "
                    f"{py_bounds} != HotUpdate.swift "
                    f"{swift['parameter_bounds']}")
    # 預設值全表比對（整組取代語意下缺席鍵的有效值，兩端
    # 不一致 = 簽發端以為合法、裝置端有效值不同）。
    if (py.get("parameter_defaults") or {}) != \
            swift["parameter_defaults"]:
        errs.append(f"parameter defaults drift: hotupdate.py "
                    f"{py.get('parameter_defaults')} != "
                    f"HotUpdate.swift {swift['parameter_defaults']}")
    # caution-danger 最小間隔（Swift minimumCautionDangerGapSeconds
    # / py MIN_TTC_GAP_SECONDS）：一邊有一邊沒有、兩邊都沒有、
    # 或值不同都紅（缺常數 = 該端沒在擋 tier 塌陷，不准靜默綠）。
    if swift.get("min_ttc_gap") is None \
            or py.get("min_ttc_gap_seconds") is None \
            or swift.get("min_ttc_gap") != py.get("min_ttc_gap_seconds"):
        errs.append(f"TTC gap drift: HotUpdate.swift "
                    f"minimumCautionDangerGapSeconds="
                    f"{swift.get('min_ttc_gap')} != hotupdate.py "
                    f"MIN_TTC_GAP_SECONDS="
                    f"{py.get('min_ttc_gap_seconds')}")
    # caution/danger 最小倍率（Swift minimumCautionDangerRatio
    # / py MIN_CAUTION_DANGER_RATIO）：同上，一邊缺、兩邊缺、
    # 值不同都紅。gap 擋不住 danger=2.2/caution=3.0（gap 0.8
    # 過、倍率僅 1.36），ratio 規則缺席即包絡破口。
    if swift.get("min_ttc_ratio") is None \
            or py.get("min_caution_danger_ratio") is None \
            or swift.get("min_ttc_ratio") \
            != py.get("min_caution_danger_ratio"):
        errs.append(f"TTC ratio drift: HotUpdate.swift "
                    f"minimumCautionDangerRatio="
                    f"{swift.get('min_ttc_ratio')} != hotupdate.py "
                    f"MIN_CAUTION_DANGER_RATIO="
                    f"{py.get('min_caution_danger_ratio')}")
    # road 遲滯帶最小間隔（Swift minimumRoadExitEnterGapM
    # / py MIN_ROAD_EXIT_ENTER_GAP_M）：同 TTC 規則，缺一
    # 邊或值不同都紅。
    if swift.get("min_road_gap") is None \
            or py.get("min_road_exit_enter_gap_m") is None \
            or swift.get("min_road_gap") \
            != py.get("min_road_exit_enter_gap_m"):
        errs.append(
            f"road gap drift: HotUpdate.swift "
            f"minimumRoadExitEnterGapM="
            f"{swift.get('min_road_gap')} != hotupdate.py "
            f"MIN_ROAD_EXIT_ENTER_GAP_M="
            f"{py.get('min_road_exit_enter_gap_m')}")
    if set(swift["parameter_defaults"]) != \
            set(swift["parameter_bounds"]):
        errs.append("HotUpdate.swift parameterDefaults keys != "
                    "parameterBounds keys")
    for key, value in swift["parameter_defaults"].items():
        lo_hi = swift["parameter_bounds"].get(key)
        if lo_hi and not lo_hi[0] <= value <= lo_hi[1]:
            errs.append(f"parameter default {key}={value} outside "
                        f"its bounds {lo_hi}")
    # 預設值本身須滿足跨參數 gap+ratio（空 parameters {} 的
    # 首包有效值就是預設表；預設違規 = 每包都違規）。
    def_danger = swift["parameter_defaults"].get("dangerTtcSeconds")
    def_caution = swift["parameter_defaults"].get("cautionTtcSeconds")
    if def_danger is not None and def_caution is not None:
        if swift.get("min_ttc_gap") is not None and \
                def_caution - def_danger \
                < swift["min_ttc_gap"] - 1e-9:
            errs.append(
                f"parameter defaults caution ({def_caution}) - "
                f"danger ({def_danger}) < minimumCautionDanger"
                f"GapSeconds ({swift['min_ttc_gap']})")
        if swift.get("min_ttc_ratio") is not None and \
                def_caution < def_danger * swift["min_ttc_ratio"] \
                - 1e-9:
            errs.append(
                f"parameter defaults caution ({def_caution}) < "
                f"danger ({def_danger}) * minimumCautionDanger"
                f"Ratio ({swift['min_ttc_ratio']})")
    # 預設 road 遲滯帶同理：預設 exit-enter 須 >= gap
    # （空 parameters {} 有效值就是預設表；兩端預設一起
    # 改到帶寬塌陷、bounds 內也紅）。預設鍵/gap 缺席已由
    # 上面的 defaults 全表與 road gap 漂移檢查紅。
    def_road_enter = swift["parameter_defaults"].get("roadEnterM")
    def_road_exit = swift["parameter_defaults"].get("roadExitM")
    if def_road_enter is not None and def_road_exit is not None \
            and swift.get("min_road_gap") is not None \
            and def_road_exit - def_road_enter \
            < swift["min_road_gap"] - 1e-9:
        errs.append(
            f"parameter defaults roadExitM ({def_road_exit}) "
            f"- roadEnterM ({def_road_enter}) < "
            f"minimumRoadExitEnterGapM "
            f"({swift['min_road_gap']}) (default road "
            "hysteresis band must not collapse)")
    # RoadAhead.Parameters 第三副本 + HotParameters 接線/
    # 衍生公式 + bounds 衍生關係（見 _road_ahead_sync_errors）。
    errs.extend(_road_ahead_sync_errors(road_ahead_text, swift))
    # UI 三檔白名單與副檔名白名單。
    if set(py.get("ui_resource_paths") or ()) != swift["ui_paths"]:
        errs.append(f"UI resource paths drift: hotupdate.py "
                    f"{sorted(py.get('ui_resource_paths') or ())} "
                    f"!= Swift {sorted(swift['ui_paths'])}")
    py_ext = {e.lstrip(".") for e in
              (py.get("allowed_extensions") or ())}
    if py_ext != swift["allowed_extensions"]:
        errs.append(f"allowed extensions drift: hotupdate.py "
                    f"{sorted(py_ext)} != Swift "
                    f"{sorted(swift['allowed_extensions'])}")
    # 託管 URL：Swift == README == hotupdate/README，且指向
    # hotupdate-dist/manifest.json（根佈局，被服務的那份）。
    url = swift["manifest_url"]
    if not url or not url.startswith("https://") or \
            not url.endswith("/hotupdate-dist/manifest.json"):
        errs.append(f"HotUpdate.swift defaultManifestURLString="
                    f"{url!r}, expected https URL ending "
                    "/hotupdate-dist/manifest.json")
    else:
        if url not in readme_text:
            errs.append("README.md manifest URL does not match "
                        "HotUpdate.swift defaultManifestURLString")
        if url not in hotupdate_readme_text:
            errs.append("hotupdate/README.md manifest URL does "
                        "not match HotUpdate.swift "
                        "defaultManifestURLString")
    # minimumPackVersion 格式（與 dist 的關係在 dist 驗證）。
    if pack_version_key(swift["minimum_pack"]) is None:
        errs.append(f"HotUpdate.swift minimumPackVersion="
                    f"{swift['minimum_pack']!r} malformed")
    # 版號同步（P0-11）：簽發端下限/標記與裝置端不一致，
    # 以前 CI 全綠、簽出的包在裝置端才被拒（或更糟：py
    # bundled 停在舊版，簽出 <= 實際 bundle 的包永遠贏不了
    # bundle 卻自以為合法）。兩種形狀都認：
    # - 常數形狀：py MINIMUM_PACK_VERSION 字面值必須 ==
    #   Swift minimumPackVersion；py BUNDLED_PACK_VERSION
    #   字面值必須 == WebUI/version.json。
    # - 執行期讀取形狀（常數消失）：bundled 改讀
    #   WebUI/version.json、minimum 改解析 Swift 錨點時，
    #   值由來源本身決定、不可能漂移，但必須有讀取證據
    #   ——常數被刪又沒接上讀取（下限/標記檢查被靜默拿掉）
    #   一樣紅。證據認字面路徑構造（"WebUI" + "version.json"
    #   或 "WebUI/version.json"）/ Swift 錨點解析呼叫；
    #   註解或 RESERVED 名單裡的 "version.json" 不算數。
    py_minimum = py.get("minimum_pack_version")
    if py_minimum is not None:
        if py_minimum != swift["minimum_pack"]:
            errs.append(
                f"minimum pack version drift: hotupdate.py "
                f"MINIMUM_PACK_VERSION={py_minimum!r} != "
                f"HotUpdate.swift minimumPackVersion="
                f"{swift['minimum_pack']!r} (signer floor and "
                "client replay floor must be identical)")
    elif not re.search(
            r"_parse_swift_constant\(\s*\"minimumPackVersion\""
            r"|minimumPackVersion[^\n]*HotUpdate\.swift"
            r"|HotUpdate\.swift[^\n]*minimumPackVersion",
            py_text):
        errs.append(
            "hotupdate.py MINIMUM_PACK_VERSION constant missing "
            "and no Swift minimumPackVersion anchor parse "
            "found; the signer replay floor must either equal "
            "the client floor or be derived from it at runtime")
    py_bundled = py.get("bundled_pack_version")
    if py_bundled is not None:
        if bundled_version is None:
            errs.append(
                "bundled version sync unverifiable: "
                "WebUI/version.json missing/malformed, cannot "
                f"compare hotupdate.py BUNDLED_PACK_VERSION="
                f"{py_bundled!r} (fail-closed)")
        elif py_bundled != bundled_version:
            errs.append(
                f"bundled version drift: hotupdate.py "
                f"BUNDLED_PACK_VERSION={py_bundled!r} != "
                f"WebUI/version.json {bundled_version!r} "
                "(signer would accept packs that can never "
                "win over the actual bundled UI, or refuse "
                "valid ones)")
    elif not (re.search(r"\"WebUI\"\s*/\s*\"version\.json\"",
                        py_text)
              or "WebUI/version.json" in py_text):
        errs.append(
            "hotupdate.py BUNDLED_PACK_VERSION constant "
            "missing and no WebUI/version.json read found; "
            "the signer bundled floor must either equal "
            "WebUI/version.json or be read from it at runtime")
    consts["py_minimum_pack"] = py_minimum
    consts["py_bundled_pack"] = py_bundled
    # 參數名須出現在 hotupdate/README（文件白名單同步的最低
    # 機器檢查；上下限數字格式文件寫法不一，不在此硬比）。
    for key in swift["parameter_bounds"]:
        if key not in hotupdate_readme_text:
            errs.append(f"hotupdate/README.md missing parameter "
                        f"{key} (whitelist documentation drift)")
    consts["swift"] = swift
    consts["py"] = py
    return errs, consts


# ----------------------------------------------------------------
# dist 根佈局驗證（P0-1/P1-4）：manifest URL 指向 main 的
# hotupdate-dist/manifest.json，裝置抓的是根三檔。發版漏複製
# 三檔到根、根三檔過期、manifest 與 packs 不一致、簽錯鑰——
# 以前 CI 全綠，裝置端才拒包（或更糟：抓到舊 UI）。這裡把
# 「被服務的根佈局」整份驗完。
def _fmt_number(v: float) -> str:
    """canonical 參數格式（與 hotupdate.py _fmt_number /
    Swift fmtNumber 同步）：<=4 位小數、去尾零、整數無小數點。
    0.40 -> "0.4"（尾零向量，P1-6）。"""
    if not math.isfinite(v):
        raise ValueError("non-finite parameter value")
    s = f"{v:.4f}".rstrip("0").rstrip(".")
    return s if s not in ("-0", "") else "0"


def _json_string(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if 0xD800 <= o <= 0xDFFF:
            raise ValueError("lone surrogate in manifest string")
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20:
            out.append(f"\\u{o:04x}")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def canonical_manifest_bytes(manifest: dict) -> bytes:
    """簽章覆蓋的 canonical bytes（CI 端獨立實作，不 import
    簽發工具——工具改版時 CI 仍以規格驗證發布包；與
    hotupdate.py canonical_bytes / Swift canonicalData 須逐
    位元組一致，canonical 向量測試另行把關）。"""
    files = ",".join(
        '{"path":%s,"sha256":%s,"size":%d}' % (
            _json_string(f["path"]), _json_string(f["sha256"]),
            f["size"])
        for f in manifest["files"])
    params = ",".join(
        "%s:%s" % (_json_string(k),
                   _fmt_number(float(manifest["parameters"][k])))
        for k in sorted(manifest["parameters"]))
    text = (
        '{"files":[%s],"minShellVersion":%s,"parameters":{%s},'
        '"signature":"","version":%s}' % (
            files, _json_string(manifest["minShellVersion"]),
            params, _json_string(manifest["version"])))
    return text.encode("utf-8")


_ED25519_MODULE = None


def _ed25519():
    global _ED25519_MODULE
    if _ED25519_MODULE is None:
        path = ROOT / "hotupdate" / "ed25519.py"
        spec = importlib.util.spec_from_file_location(
            "ci_hotupdate_ed25519", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _ED25519_MODULE = module
    return _ED25519_MODULE


def _parse_manifest(raw: bytes, label: str, errs: list):
    def no_dupes(pairs):
        keys = [k for k, _ in pairs]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate keys")
        return dict(pairs)
    try:
        doc = json.loads(raw, object_pairs_hook=no_dupes)
    except ValueError as exc:
        errs.append(f"{label} unparseable: {exc}")
        return None
    if not isinstance(doc, dict) or set(doc) != {
            "version", "minShellVersion", "files", "parameters",
            "signature"}:
        errs.append(f"{label} must contain exactly version/"
                    f"minShellVersion/files/parameters/signature, "
                    f"got {sorted(doc) if isinstance(doc, dict) else doc!r}")
        return None
    return doc


def _manifest_content_errors(manifest, label, consts,
                             bundled_version, today):
    """manifest 內容與殼的關係（P1-4）：版號/minShell/參數/
    檔案清單形狀。簽章與實檔 hash 在 dist_layout_errors。"""
    errs = []
    version = manifest["version"]
    key = pack_version_key(version)
    if key is None:
        errs.append(f"{label} version={version!r} malformed "
                    "(YYYY.MM.DD-<seq>, seq >= 1, real date)")
    else:
        if bundled_version:
            bkey = pack_version_key(bundled_version)
            if bkey and key < bkey:
                errs.append(
                    f"{label} version {version} must be >= bundled "
                    f"marker {bundled_version} (dist behind the "
                    "bundled marker is stale; equal means the "
                    "bundled trio is that pack and the new shell "
                    "uses it directly without a hot-update "
                    "takeover, v1.42)")
        minimum = consts.get("minimum_pack")
        mkey = pack_version_key(minimum) if minimum else None
        if mkey and key < mkey:
            errs.append(
                f"{label} version {version} < minimumPackVersion "
                f"{minimum} (shell rejects it as replay)")
        pack_date = datetime.date(key[0], key[1], key[2])
        if pack_date < datetime.date(2020, 1, 1) or \
                pack_date > today + datetime.timedelta(days=31):
            errs.append(
                f"{label} version {version} outside sane date "
                "range (client isSanePackVersion: >=2020-01-01, "
                "<= today+31d)")
    min_shell = manifest["minShellVersion"]
    shell = consts.get("shell_version")
    if shell_version_key(min_shell) is None:
        errs.append(f"{label} minShellVersion={min_shell!r} "
                    "malformed")
    elif shell and not shell_at_least(shell, min_shell):
        errs.append(
            f"{label} minShellVersion {min_shell} > current shell "
            f"{shell} (no installed shell can take this pack)")
    bounds = consts.get("parameter_bounds") or {}
    defaults = consts.get("parameter_defaults") or {}
    params = manifest["parameters"]
    if not isinstance(params, dict):
        errs.append(f"{label} parameters must be an object")
        params = {}
    if len(params) > len(bounds):
        errs.append(f"{label} has more parameters than the "
                    "shell whitelist")
    for name, value in params.items():
        if name not in bounds:
            errs.append(f"{label} parameter {name!r} not in shell "
                        "whitelist")
            continue
        if not isinstance(value, (int, float)) or \
                isinstance(value, bool) or not math.isfinite(value):
            errs.append(f"{label} parameter {name}={value!r} is "
                        "not a finite number")
            continue
        lo, hi = bounds[name]
        if not lo <= float(value) <= hi:
            errs.append(f"{label} parameter {name}={value} "
                        f"outside [{lo}, {hi}]")
        if round(float(value), 4) != float(value):
            errs.append(f"{label} parameter {name}={value} has "
                        "more than 4 decimal places")
    # 跨參數以有效值判（缺鍵補預設，整組取代語意；與客戶端
    # effectiveParameters / hotupdate.py validate_parameters
    # 同語意）：gap 與 ratio 兩條都要過，缺一條常數（consts
    # 沒帶）即紅，不准靜默跳過該規則。
    danger = params.get("dangerTtcSeconds",
                        defaults.get("dangerTtcSeconds"))
    caution = params.get("cautionTtcSeconds",
                         defaults.get("cautionTtcSeconds"))
    if isinstance(danger, (int, float)) and \
            not isinstance(danger, bool) and \
            isinstance(caution, (int, float)) and \
            not isinstance(caution, bool) and \
            math.isfinite(danger) and math.isfinite(caution):
        gap = consts.get("min_ttc_gap")
        if gap is None:
            errs.append(
                f"{label} cannot verify TTC gap rule: "
                "minimumCautionDangerGapSeconds missing from "
                "sync constants")
        elif danger >= caution or caution - danger < gap - 1e-9:
            errs.append(
                f"{label} effective cautionTtcSeconds ({caution})"
                f" - dangerTtcSeconds ({danger}) must be >= "
                f"{gap} (TTC gap rule; warning tiers must not "
                "collapse)")
        ratio = consts.get("min_ttc_ratio")
        if ratio is None:
            errs.append(
                f"{label} cannot verify TTC ratio rule: "
                "minimumCautionDangerRatio missing from sync "
                "constants")
        elif caution < danger * ratio - 1e-9:
            errs.append(
                f"{label} effective cautionTtcSeconds ({caution})"
                f" must be >= {ratio}x effective "
                f"dangerTtcSeconds ({danger}) (TTC ratio rule; "
                "warning tiers must not collapse)")
    # road 遲滯帶以有效值判（缺鍵補預設，與客戶端/
    # 簽發端同語意）；常數缺席即紅不靜默跳過。
    road_enter = params.get("roadEnterM",
                            defaults.get("roadEnterM"))
    road_exit = params.get("roadExitM",
                           defaults.get("roadExitM"))
    if isinstance(road_enter, (int, float)) and \
            not isinstance(road_enter, bool) and \
            isinstance(road_exit, (int, float)) and \
            not isinstance(road_exit, bool) and \
            math.isfinite(road_enter) and \
            math.isfinite(road_exit):
        road_gap = consts.get("min_road_gap")
        if road_gap is None:
            errs.append(
                f"{label} cannot verify road gap rule: "
                "minimumRoadExitEnterGapM missing from sync "
                "constants")
        elif road_exit - road_enter < road_gap - 1e-9:
            errs.append(
                f"{label} effective roadExitM ({road_exit})"
                f" - roadEnterM ({road_enter}) must be >= "
                f"{road_gap} (road hysteresis band must not "
                "collapse)")
    files = manifest["files"]
    ui_paths = consts.get("ui_paths") or set()
    if not isinstance(files, list):
        errs.append(f"{label} files must be a list")
        files = []
    paths = []
    for entry in files:
        if not isinstance(entry, dict) or set(entry) != {
                "path", "sha256", "size"}:
            errs.append(f"{label} file entry malformed: {entry!r}")
            continue
        paths.append(entry["path"])
        if not re.fullmatch(r"[0-9a-f]{64}",
                            entry["sha256"] or ""):
            errs.append(f"{label} file {entry['path']!r} sha256 "
                        "malformed")
        if not isinstance(entry["size"], int) or \
                isinstance(entry["size"], bool) or \
                entry["size"] <= 0 or \
                entry["size"] > 5 * 1024 * 1024:
            errs.append(f"{label} file {entry['path']!r} size "
                        f"{entry['size']!r} invalid (UI trio cap "
                        "5MB)")
    if set(paths) != set(ui_paths) or len(paths) != len(ui_paths):
        errs.append(
            f"{label} files {sorted(map(str, paths))} must be "
            f"exactly the UI trio {sorted(ui_paths)} (root flat "
            "layout the shell downloads)")
    if paths != sorted(paths):
        errs.append(f"{label} files not sorted by path "
                    "(canonical signing order)")
    return errs


def _pack_dir_errors(pack_dir: Path, manifest, label: str,
                     expected=None):
    """目錄實檔與 manifest hash/size 相符、條目恰如預期
    （pack 恰四檔；dist 根另加 packs/）。"""
    errs = []
    entries = {p.name for p in pack_dir.iterdir()}
    if expected is None:
        expected = {"manifest.json", "index.html", "style.css",
                    "bridge.js"}
    if entries != expected:
        errs.append(f"{label} entries {sorted(entries)} != "
                    f"{sorted(expected)}")
    for entry in manifest["files"]:
        path = pack_dir / entry["path"]
        if not path.is_file():
            errs.append(f"{label} missing file {entry['path']}")
            continue
        data = path.read_bytes()
        if len(data) != entry["size"]:
            errs.append(f"{label} {entry['path']} size "
                        f"{len(data)} != manifest {entry['size']}")
        if hashlib.sha256(data).hexdigest() != entry["sha256"]:
            errs.append(f"{label} {entry['path']} sha256 does "
                        "not match manifest (stale or corrupted "
                        "copy)")
    return errs


def dist_layout_errors(base: Path, consts: dict,
                       bundled_version=None, today=None) -> list:
    """hotupdate-dist 根佈局全驗（目錄不存在直接紅：dist 已
    宣告部署，缺席不是未發布狀態；存在就必須完整——半套
    發布比未發布更糟）。"""
    errs = []
    if not base.is_dir():
        return [f"hotupdate-dist absent at {base}; dist is "
                "declared deployed to the public dist repo and "
                "must exist in this repo"]
    if today is None:
        today = datetime.datetime.now(datetime.timezone.utc).date()
    root_entries = {p.name for p in base.iterdir()}
    expected_root = {"manifest.json", "index.html", "style.css",
                     "bridge.js", "packs"}
    if root_entries != expected_root:
        errs.append(
            f"hotupdate-dist root entries {sorted(root_entries)} "
            f"!= {sorted(expected_root)} (served root layout is "
            "manifest + UI trio + packs/ archive; missing root "
            "files = release copy step was skipped)")
    manifest_path = base / "manifest.json"
    if not manifest_path.is_file():
        return errs
    raw = manifest_path.read_bytes()
    if len(raw) > 1 << 20:
        errs.append("hotupdate-dist/manifest.json exceeds the "
                    "1MB client manifest cap")
    manifest = _parse_manifest(raw, "hotupdate-dist/manifest.json",
                               errs)
    if manifest is None:
        return errs
    errs += _manifest_content_errors(
        manifest, "hotupdate-dist/manifest.json", consts,
        bundled_version, today)
    # 簽章以殼內公鑰驗證（簽錯鑰/竄改在此紅，不等裝置拒包）。
    pub_b64 = consts.get("public_key")
    signature = manifest["signature"]
    try:
        sig_raw = base64.b64decode(signature, validate=True) \
            if isinstance(signature, str) else b""
        pub_raw = base64.b64decode(pub_b64, validate=True) \
            if pub_b64 else b""
    except ValueError:
        sig_raw, pub_raw = b"", b""
    if len(sig_raw) != 64 or \
            base64.b64encode(sig_raw).decode() != signature:
        errs.append("hotupdate-dist/manifest.json signature is "
                    "not canonical base64 of 64 bytes")
    elif len(pub_raw) != 32:
        errs.append("cannot verify dist signature: shell public "
                    "key missing/malformed")
    else:
        try:
            canonical = canonical_manifest_bytes(manifest)
        except (ValueError, KeyError, TypeError) as exc:
            errs.append(f"hotupdate-dist/manifest.json canonical "
                        f"bytes unbuildable: {exc}")
        else:
            if not _ed25519().verify(pub_raw, canonical, sig_raw):
                errs.append(
                    "hotupdate-dist/manifest.json signature does "
                    "not verify against the shell publicKeyBase64 "
                    "(wrong signing key or tampered manifest)")
    # 根三檔 hash/size 與 manifest 相符（被服務的那份）。
    errs += _pack_dir_errors(base, manifest, "hotupdate-dist root",
                             expected=expected_root)
    # packs/ 存檔：恰根版一版（見下）、該版恰四檔、manifest
    # 版號與目錄名一致、實檔
    # hash 相符；根 manifest 必須與 packs/<根版號>/ 位元組相同，
    # 根三檔與該 pack 三檔位元組相同（漏複製/複製到一半在此紅）。
    # 舊 pack 簽章不重驗（金鑰輪換後舊包本就被 minimumPackVersion
    # 封殺；根包簽章已驗且與其 pack 副本位元組相同）。
    packs_dir = base / "packs"
    if packs_dir.is_dir():
        pack_names = sorted(p.name for p in packs_dir.iterdir())
        # packs 恰一版（與 hotupdate.py verify-dist 同規則，
        # 消除舊矛盾：static gate 曾容許多版歷史包、verify-dist
        # 硬擋，同一棵樹一邊綠一邊紅）。舊版存檔移出 dist 到
        # 本機存檔區（hotupdate/README §5.7），dist 內只留根版。
        root_version = manifest["version"]
        if pack_names != [root_version]:
            errs.append(
                f"hotupdate-dist/packs must contain exactly the "
                f"root version {root_version!r}, found "
                f"{pack_names} (same rule as hotupdate.py "
                "verify-dist; move old packs out of dist to the "
                "local archive, do not keep history in dist)")
        for name in pack_names:
            pack_dir = packs_dir / name
            if not pack_dir.is_dir() or \
                    pack_version_key(name) is None:
                errs.append(f"hotupdate-dist/packs/{name} is not "
                            "a version directory")
                continue
            pack_manifest_path = pack_dir / "manifest.json"
            if not pack_manifest_path.is_file():
                errs.append(f"hotupdate-dist/packs/{name}/"
                            "manifest.json missing")
                continue
            pack_manifest = _parse_manifest(
                pack_manifest_path.read_bytes(),
                f"hotupdate-dist/packs/{name}/manifest.json", errs)
            if pack_manifest is None:
                continue
            if pack_manifest["version"] != name:
                errs.append(
                    f"hotupdate-dist/packs/{name}/manifest.json "
                    f"version {pack_manifest['version']!r} != "
                    "directory name")
            errs += _pack_dir_errors(
                pack_dir, pack_manifest,
                f"hotupdate-dist/packs/{name}")
        version = manifest["version"]
        current_pack = packs_dir / version \
            if isinstance(version, str) else None
        if current_pack is None or not current_pack.is_dir():
            errs.append(
                f"hotupdate-dist/packs/{version} archive missing "
                "for the served root manifest version")
        else:
            archived = current_pack / "manifest.json"
            if archived.is_file() and archived.read_bytes() != raw:
                errs.append(
                    "hotupdate-dist/manifest.json differs from "
                    f"packs/{version}/manifest.json (root copy "
                    "is stale or from another release)")
            for name in ("index.html", "style.css", "bridge.js"):
                root_file, pack_file = base / name, \
                    current_pack / name
                if root_file.is_file() and pack_file.is_file() and \
                        root_file.read_bytes() != \
                        pack_file.read_bytes():
                    errs.append(
                        f"hotupdate-dist/{name} differs from "
                        f"packs/{version}/{name} (root trio copy "
                        "is stale)")
    else:
        # packs 是一般檔案（或缺席）時根條目名仍湊齊
        # expected_root，舊版 is_dir() 為假就整段存檔檢查
        # 靜默跳過、假通過；存在就必須是目錄。
        errs.append(
            "hotupdate-dist/packs is not a directory "
            "(packs archive must be a directory of version "
            "packs; a regular file there skips every archive "
            "check)")
    return errs


# dist ↔ WebUI 同步（阻斷修復A）：dist_layout_errors 只驗
# dist 自身自洽（根三檔 hash 符合自己 manifest、根與 packs
# 副本相同），驗不出「WebUI 已改、dist 還是舊包」——舊包
# 2026.12.20-2（bridge 900ms/index 416 文案）落後 WebUI
# （1200ms/768）時 CI 全綠、裝置卻套到舊 UI。故另加：dist
# 根三檔（被服務的那份）與 packs/<根版號>/ 三檔，逐檔
# sha256 必須等於現行 WebUI 三檔；內容漂移（改 WebUI 沒
# 重打包、或打包後又改 WebUI）即紅，修法是升版號重打包
# 重簽（hotupdate/README §5），不是改這裡放行。
# 關鍵契約另行明示（hash 相等只證明兩邊一樣，不證明一樣
# 的是對的版本——兩邊一起退回舊值 hash 照樣相等）：
# - bridge.js 圖齡上限 1200ms（鏡像原生
#   DepthEstimator.maxDepthAgeSeconds=1.2s）：STALE_STATE_MS
#   恰一處 = 1200、depthFresh 判定 <= 1200，不得殘留 900。
# - index.html 深度模型文案 768×768（YOLO26n-depth 768
#   輸入），不得殘留 640×640 舊文案。
# 契約值變更（原生改圖齡/換模型尺寸）須同步改這裡與
# WebUI/dist，CI 紅是刻意的提醒，不是誤報。
DIST_WEBUI_TRIO = ("index.html", "style.css", "bridge.js")


def _webui_contract_errors(label: str, bridge: bytes,
                           index: bytes) -> list:
    errs = []
    bridge_text = bridge.decode("utf-8", errors="replace")
    stale = re.findall(r"STALE_STATE_MS\s*=\s*(\d+)",
                       bridge_text)
    if stale != ["1200"]:
        errs.append(
            f"{label} bridge.js STALE_STATE_MS assignments="
            f"{stale}, expected exactly ['1200'] (1200ms mirrors "
            "DepthEstimator.maxDepthAgeSeconds=1.2s; 900 is the "
            "stale pre-640 pack value)")
    if "<= 1200" not in bridge_text or "<= 900" in bridge_text:
        errs.append(
            f"{label} bridge.js depth-fresh bound must be "
            "'<= 1200' with no '<= 900' residue (1200ms depth-age "
            "contract)")
    index_text = index.decode("utf-8", errors="replace")
    if "768×768" not in index_text or "640×640" in index_text:
        errs.append(
            f"{label} index.html depth-model copy must state "
            "768×768 with no 640×640 residue (YOLO26n-depth "
            "768-input contract)")
    return errs


def dist_webui_sync_errors(dist: Path, webui: Path) -> list:
    """dist 三檔 ↔ WebUI 三檔逐檔 hash 同步 + 關鍵契約。

    dist 不存在直接紅（已宣告部署，與 dist_layout_errors
    同語意）；dist 存在但 WebUI 三檔缺席或任一檔漂移即紅。"""
    errs = []
    if not dist.is_dir():
        return [f"hotupdate-dist absent at {dist}; dist is "
                "declared deployed to the public dist repo and "
                "must exist in this repo"]
    webui_bytes = {}
    for name in DIST_WEBUI_TRIO:
        path = webui / name
        if not path.is_file():
            errs.append(f"WebUI/{name} missing; dist↔WebUI sync "
                        "cannot be verified (fail-closed)")
        else:
            webui_bytes[name] = path.read_bytes()
    # 被服務的根三檔 + packs/<根版號>/ 存檔三檔都要等於
    # WebUI（根與存檔互等已由 dist_layout_errors 把關，
    # 這裡兩處都比是防其中一處被單獨換舊時錯誤訊息指名）。
    targets = [("hotupdate-dist", dist)]
    manifest_path = dist / "manifest.json"
    version = None
    if manifest_path.is_file():
        try:
            version = json.loads(
                manifest_path.read_bytes()).get("version")
        except ValueError:
            version = None
    if isinstance(version, str) and \
            pack_version_key(version) is not None:
        pack_dir = dist / "packs" / version
        if pack_dir.is_dir():
            targets.append(
                (f"hotupdate-dist/packs/{version}", pack_dir))
    for label, base in targets:
        for name in DIST_WEBUI_TRIO:
            if name not in webui_bytes:
                continue
            path = base / name
            if not path.is_file():
                errs.append(f"{label}/{name} missing; dist is "
                            "behind or incomplete vs WebUI")
                continue
            data = path.read_bytes()
            if hashlib.sha256(data).hexdigest() != \
                    hashlib.sha256(webui_bytes[name]).hexdigest():
                errs.append(
                    f"{label}/{name} sha256 != WebUI/{name} "
                    "(dist pack is stale vs current WebUI; "
                    "repack with a new version and re-sign per "
                    "hotupdate/README §5, do not edit dist files "
                    "by hand)")
    if "bridge.js" in webui_bytes and "index.html" in webui_bytes:
        errs += _webui_contract_errors(
            "WebUI", webui_bytes["bridge.js"],
            webui_bytes["index.html"])
    root_bridge, root_index = dist / "bridge.js", dist / "index.html"
    if root_bridge.is_file() and root_index.is_file():
        errs += _webui_contract_errors(
            "hotupdate-dist", root_bridge.read_bytes(),
            root_index.read_bytes())
    return errs



def marker_dist_sync_errors(bundled_version, dist_version,
                            dist_has_parameters=False):
    """bundle 標記與 dist 版號同步（v1.42 防落後）：
    bundled WebUI 三檔與 dist 三檔逐檔相等
    （dist_webui_sync_errors 把關），標記就必須等於
    dist 版號——標記落後（-47 vs dist -48）會讓新殼
    被同內容熱更新包接管走試啟動/健康確認，徒增
    冷啟動工作；標記超前 dist 則 dist 已陳舊。發新
    包時同批升標記到新版號，舊殼以 > 舊標記勝出，
    新殼直接用 bundled 同版內容。任一版號缺失/格式
    壞回錯（fail-closed，不假綠）。"""
    bkey = pack_version_key(bundled_version) \
        if isinstance(bundled_version, str) else None
    dkey = pack_version_key(dist_version) \
        if isinstance(dist_version, str) else None
    if bkey is None or dkey is None:
        return [f"bundled marker {bundled_version!r} / dist "
                f"version {dist_version!r} missing or "
                "malformed; marker-dist sync unverifiable "
                "(fail-closed)"]
    # 參數包例外：parameters 非空的包必須 > 標記才勝出
    # （等於標記且帶參數 = 同版不同內容，verify-dist 拒絕），
    # 新殼冷啟動走試啟動接管參數是設計意圖，非落後。
    if bkey < dkey and dist_has_parameters:
        return []
    if bkey != dkey:
        return [f"bundled marker {bundled_version} != dist "
                f"version {dist_version} (marker must stay "
                "in sync with dist: bundled trio equals dist "
                "trio, a lagging marker makes the new shell "
                "take a same-content hot-update trial at "
                "cold start; bump WebUI/version.json in the "
                "same batch as the pack)"]
    return []


def dist_minshell_errors(manifest, bundled_version,
                         shell_version, bridge_text: str) -> list:
    """新 UI 依賴 openNativeControl（殼 0.1.4 才有）：dist
    版號 > bundle 標記（會勝出）時 minShell 必須 >= 現行殼，
    否則舊殼 0.1.3 會套上缺橋接的 UI。dist 等於標記
    （v1.42 同步常態，新殼用 bundled 同版）不觸發。model
    pack 不走此檢查（IO 契約未變，minShell 維持 0.1.3）。"""
    if not isinstance(manifest, dict):
        return []
    version = manifest.get("version")
    min_shell = manifest.get("minShellVersion")
    vkey = pack_version_key(version) \
        if isinstance(version, str) else None
    bkey = pack_version_key(bundled_version) \
        if isinstance(bundled_version, str) else None
    if vkey is None or bkey is None or vkey <= bkey:
        return []
    if "openNativeControl" not in (bridge_text or ""):
        return []
    if shell_version and isinstance(min_shell, str) and \
            shell_at_least(min_shell, shell_version):
        return []
    return [f"hotupdate-dist minShellVersion {min_shell!r} < "
            f"current shell {shell_version!r} but dist "
            f"{version} beats bundled marker "
            f"{bundled_version} and current WebUI requires "
            "openNativeControl (shell 0.1.4+); repack with "
            f"--min-shell {shell_version} so old shells refuse "
            "it and keep the bundled UI"]

def dist_readme_version_errors(readme_text: str,
                               dist_version) -> list:
    """hotupdate/README「目前 dist `X`」須全等根 manifest 版號。

    文件版號曾漂移（README 停在 -6、本機/公開 dist 已 -25），
    讀文件的人會以為未部署/舊版。至少一處、且每處都等於
    dist_version 才過；升版重打包須同步改 README。"""
    found = re.findall(r"目前 dist `([^`]+)`", readme_text)
    if not found:
        return ["hotupdate/README.md has no 目前 dist `<version>` "
                "marker; current dist version must be documented "
                "and kept in sync with hotupdate-dist/manifest.json"]
    return [f"hotupdate/README.md 目前 dist {v!r} != "
            f"hotupdate-dist version {dist_version!r} "
            "(doc drift: update README on every repack)"
            for v in found if v != dist_version]


def release_record_errors(record_path: Path, dist: Path,
                          dist_version) -> list:
    """發布紀錄 hotupdate/last-published.json 同步（Howard
    2026-12-21 verify-dist 關係）：紀錄已建立，缺席即紅
    （刪除紀錄不得成為退回 fallback 的降級路徑；工具本身
    無來源 fallback 只供紀錄建立前的 bootstrap）；格式
    必須正確、版號
    不得超前 dist（紀錄宣稱已發布比候選還新的版 = 造假/
    漂移）；紀錄 == dist 時 manifestSha256 必須等於根
    manifest 位元組雜湊（同版號不同被服務產物即紅）；
    紀錄 < dist 放行（candidate 批次，發布後補紀錄）。"""
    if record_path.is_symlink():
        return [f"release record {record_path} is a symlink; "
                "refusing"]
    if not record_path.is_file():
        return [f"release record {record_path} absent; it is "
                "the last-published baseline and deleting it "
                "must not downgrade verify-dist to fallback"]
    try:
        raw = record_path.read_bytes()
    except OSError as exc:
        return [f"release record unreadable: {exc}"]
    if len(raw) > 64 * 1024 or b"\\" in raw:
        return ["release record too large or contains backslash "
                "escapes; refusing"]
    def no_dupes(pairs):
        keys = [k for k, _ in pairs]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate keys")
        return dict(pairs)
    try:
        record = json.loads(raw, object_pairs_hook=no_dupes)
    except ValueError as exc:
        return [f"release record unparseable: {exc}"]
    if not isinstance(record, dict) \
            or set(record) != {"version", "manifestSha256"}:
        return ['release record must be exactly {"version": '
                '"YYYY.MM.DD-<seq>", "manifestSha256": '
                '"<64 lowercase hex>"}']
    digest = record.get("manifestSha256")
    if not isinstance(digest, str) \
            or not re.fullmatch(r"[0-9a-f]{64}", digest):
        return ["release record manifestSha256 must be 64 "
                "lowercase hex chars"]
    record_key = pack_version_key(record.get("version"))
    dist_key = pack_version_key(dist_version)
    if record_key is None or dist_key is None:
        return [f"release record version {record.get('version')!r} "
                f"/ dist version {dist_version!r} malformed; "
                "sync unverifiable (fail-closed)"]
    if record_key > dist_key:
        return [f"release record {record['version']} is ahead "
                f"of dist {dist_version} (record claims a newer "
                "release than the candidate; fix the record or "
                "the dist, do not publish against it)"]
    if record_key == dist_key:
        try:
            manifest_sha256 = hashlib.sha256(
                (dist / "manifest.json").read_bytes()).hexdigest()
        except OSError as exc:
            return [f"dist manifest unreadable for release "
                    f"record check: {exc}"]
        if manifest_sha256 != digest:
            return [f"release record {record['version']} "
                    f"manifestSha256 {digest} != dist manifest "
                    f"{manifest_sha256} (same version, different "
                    "served manifest)"]
    return []


def check_hotupdate():
    swift_text = read("Sources/HotUpdate.swift")
    py_text = read("hotupdate/hotupdate.py")
    # bundled 標記先解析：版號同步（py BUNDLED_PACK_VERSION
    # == WebUI/version.json）在 sync_constant_errors 內比，
    # 標記缺席/格式壞傳 None 讓它 fail-closed。
    bundled_version = None
    marker = ROOT / "WebUI" / "version.json"
    if not marker.is_file():
        err("missing WebUI/version.json bundled version marker "
            "(hot packs compare against it; without it a stale "
            "pack could shadow a newer bundled UI)")
    else:
        raw = marker.read_bytes()
        for e in bundled_marker_errors(raw):
            err(e)
        try:
            bundled_version = json.loads(raw).get("version")
        except ValueError:
            bundled_version = None
        if pack_version_key(bundled_version) is None:
            bundled_version = None
    sync_errs, consts = sync_constant_errors(
        swift_text, py_text, read("project.yml"), read("README.md"),
        read("hotupdate/README.md"),
        bundled_version=bundled_version,
        road_ahead_text=read("Sources/RoadAhead.swift"))
    for e in sync_errs:
        err(e)
    whitelist = seed_shape_whitelist(consts.get("swift"),
                                     consts.get("py"))
    # project.yml 必須以 folder reference 把整個 WebUI/（含
    # version.json）進 bundle；逐檔列舉漏了標記在此吵。
    project = read("project.yml")
    if "path: WebUI" not in project or "type: folder" not in project:
        err("project.yml must include WebUI as a folder reference "
            "so version.json ships in the bundle")
    # verify_ipa 的 WebUI allowlist/必要檔須含 version.json，
    # 否則 CI 產物斷言會把正確 bundle 判成多檔（或漏驗標記）。
    verify_ipa = read("ci/verify_ipa.py")
    if '"version.json"' not in verify_ipa \
            or "WebUI/version.json" not in verify_ipa:
        err("ci/verify_ipa.py WebUI allowlist/required entries "
            "must include version.json")
    # seed/私鑰：repo 全樹檔名+形狀、dist 另加內容標記。
    for e in repo_seed_errors(ROOT, whitelist):
        err(e)
    dist = ROOT / "hotupdate-dist"
    if not dist.is_dir():
        # 已宣告部署至公開 dist repo：缺席即紅（不再是
        # 未發布 warning）。三個 dist 檢查函式各自也對缺席
        # 回錯，這裡只報一次、不重複洗版。
        err("hotupdate-dist/ absent; dist is declared deployed "
            "to Howard4995/pedestrian-alert-dist and must exist "
            "in this repo (served root layout cannot be "
            "verified, updates would 404 fail-closed)")
    else:
        for e in hotupdate_dist_errors(dist, whitelist):
            err(e)
        for e in dist_layout_errors(dist, consts, bundled_version):
            err(e)
        # dist 自洽不夠：三檔還須等於現行 WebUI（舊包落後
        # WebUI 時 dist_layout 全綠、裝置套舊 UI，見
        # dist_webui_sync_errors 註解）。
        for e in dist_webui_sync_errors(dist, ROOT / "WebUI"):
            err(e)
        # 文件版號同步：README 目前 dist == 根 manifest 版號。
        try:
            dist_version = json.loads(
                (dist / "manifest.json").read_bytes()).get("version")
        except (OSError, ValueError):
            dist_version = None
        for e in dist_readme_version_errors(
                read("hotupdate/README.md"), dist_version):
            err(e)
        try:
            _dist_params = json.loads(
                (dist / "manifest.json").read_bytes()
            ).get("parameters") or {}
        except (OSError, ValueError, AttributeError):
            _dist_params = {}
        for e in marker_dist_sync_errors(
                bundled_version, dist_version,
                dist_has_parameters=bool(_dist_params)):
            err(e)
        for e in release_record_errors(
                ROOT / "hotupdate" / "last-published.json",
                dist, dist_version):
            err(e)
        try:
            dist_manifest = json.loads(
                (dist / "manifest.json").read_bytes())
        except (OSError, ValueError):
            dist_manifest = None
        for e in dist_minshell_errors(
                dist_manifest, bundled_version,
                consts.get("shell_version"),
                read("WebUI/bridge.js")):
            err(e)


def _strip_code_comments(text: str, js: bool = False,
                         keep_strings: bool = True) -> str:
    """剔除 Swift/JS 註解（保留換行）；keep_strings=False
    時連字串內容一併剔除（字串內插的程式碼保留）。

    needle 盲點修復（第27項後半）：舊版尾段契約檢查全是
    raw `needle in text`——把 needle 寫進註解（或字串
    字面量）就能假綠，實作刪掉也照樣通過；反之禁止式
    needle 出現在註解又誤紅。此掃描器讓 needle 只認
    真程式碼：Swift 巢狀區塊註解、多行字串、字串內插；
    JS regex literal（/[&<>"']/ 內的引號不可誤吞後文）、
    template literal 與 ${} 內插皆處理。
    """
    out = []
    # stack: (kind, aux)；code aux=內插括號深度（None=一般
    # 程式碼）；block aux=巢狀深度；string aux=引號字元。
    stack = [("code", None)]
    prev = ""  # 前一個有效（非空白）程式碼字元，JS regex 判定用
    i, n = 0, len(text)
    while i < n:
        kind, aux = stack[-1]
        c = text[i]
        two = text[i:i + 2]
        if kind == "line":
            if c == "\n":
                stack.pop()
                out.append(c)
            else:
                out.append(" ")
            i += 1
            continue
        if kind == "block":
            if two == "/*" and not js:
                stack[-1] = ("block", aux + 1)
                out.append("  ")
                i += 2
            elif two == "*/":
                out.append("  ")
                i += 2
                if aux == 1:
                    stack.pop()
                else:
                    stack[-1] = ("block", aux - 1)
            else:
                out.append("\n" if c == "\n" else " ")
                i += 1
            continue
        if kind in ("string", "mlstring", "template"):
            emit = c if keep_strings else (
                "\n" if c == "\n" else " ")
            if isinstance(aux, tuple):
                # Swift raw string #"…"# / ##"…"##（含多行
                # #"""…"""#）：終止符須帶同數 #，內插是
                # \#…#(，一般 " 與 \( 只是內容。舊掃描器
                # 不認 raw，needle 塞進 raw string 會被當
                # 程式碼假綠、raw 內引號還會吞後文。
                hashes, multi = aux[1], aux[2]
                term = ('"""' if multi else '"') + hashes
                if text.startswith(term, i):
                    out.append(term if keep_strings
                               else " " * len(term))
                    i += len(term)
                    stack.pop()
                    prev = '"'
                    continue
                if text.startswith("\\" + hashes + "(", i):
                    out.append("\\" + hashes + "("
                               if keep_strings
                               else " " * (len(hashes) + 2))
                    i += len(hashes) + 2
                    stack.append(("code", 1))
                    prev = "("
                    continue
                if c == "\n" and not multi:
                    out.append(c)
                    i += 1
                    stack.pop()
                    continue
                out.append(emit)
                i += 1
                continue
            if kind == "mlstring" and text[i:i + 3] == '"""':
                out.append('"""' if keep_strings else "   ")
                i += 3
                stack.pop()
                prev = '"'
                continue
            interp = "\\(" if not js else "${"
            if two == interp:
                out.append(two if keep_strings else "  ")
                i += 2
                stack.append(("code", 1))
                prev = "("
                continue
            if c == "\\" and i + 1 < n:
                out.append(text[i:i + 2] if keep_strings
                           else " \n" if text[i + 1] == "\n"
                           else "  ")
                i += 2
                continue
            if kind == "string" and c == aux:
                out.append(emit)
                i += 1
                stack.pop()
                prev = aux
                continue
            if kind == "template" and c == "`":
                out.append(emit)
                i += 1
                stack.pop()
                prev = "`"
                continue
            if kind == "string" and c == "\n":
                # 未閉合字串：復原為程式碼，不吞後文。
                out.append(c)
                i += 1
                stack.pop()
                continue
            out.append(emit)
            i += 1
            continue
        if kind == "regex":
            out.append(c if keep_strings else " ")
            if c == "\\" and i + 1 < n:
                out.append(text[i + 1] if keep_strings else " ")
                i += 2
                continue
            if c == "[":
                stack[-1] = ("regex", True)
            elif c == "]":
                stack[-1] = ("regex", False)
            elif c == "/" and not aux:
                stack.pop()
                prev = "/"
            elif c == "\n":
                stack.pop()
            i += 1
            continue
        # code
        if two == "//":
            stack.append(("line", None))
            out.append("  ")
            i += 2
            continue
        if two == "/*":
            stack.append(("block", 1))
            out.append("  ")
            i += 2
            continue
        if not js and c == "#":
            m = re.match(r'(#+)(""")?', text[i:])
            if m and (m.group(2)
                      or text[i + len(m.group(1)):][:1] == '"'):
                multi = bool(m.group(2))
                opener = m.group(1) + ('"""' if multi else '"')
                stack.append(("string" if not multi
                              else "mlstring",
                              ("raw", m.group(1), multi)))
                out.append(opener if keep_strings
                           else " " * len(opener))
                i += len(opener)
                continue
        if not js and text[i:i + 3] == '"""':
            stack.append(("mlstring", None))
            out.append('"""' if keep_strings else "   ")
            i += 3
            continue
        if c == '"' or (js and c == "'"):
            stack.append(("string", c))
            out.append(c if keep_strings else " ")
            i += 1
            continue
        if js and c == "`":
            stack.append(("template", None))
            out.append(c if keep_strings else " ")
            i += 1
            continue
        if js and c == "/" and (
                prev == "" or prev in "(,=:[!&|?{};+-*%<>^~"):
            stack.append(("regex", False))
            out.append(c if keep_strings else " ")
            i += 1
            continue
        if aux is not None:
            if c == "(" or (js and c == "{"):
                stack[-1] = ("code", aux + 1)
            elif c == ")" or (js and c == "}"):
                if aux == 1:
                    stack.pop()
                    out.append(c if keep_strings else " ")
                    i += 1
                    prev = c
                    continue
                stack[-1] = ("code", aux - 1)
        out.append(c)
        if not c.isspace():
            prev = c
        i += 1
    return "".join(out)


def needle_in_code(text: str, needle: str,
                   js: bool = False) -> bool:
    """needle 是否出現在真程式碼（非註解）中。

    含引號或 CJK 的 needle 本身就是字串內容契約
    （UI 文案、QL/參數鍵），只剔註解、保留字串比對；
    純程式碼形狀的 needle 連字串內容一併剔除——把
    `preferredContentSize = CGSize(...)` 寫成字串
    字面量不算實作。
    """
    keep_strings = ('"' in needle or "'" in needle
                    or "\\(" in needle
                    or any(ord(ch) > 0x2FFF for ch in needle))
    hay = _strip_code_comments(text, js=js,
                               keep_strings=keep_strings)
    return needle in hay


def needle_errors(checks, prefix: str, js_texts=()) -> list:
    """(text, needle, msg) 清單的行為化 needle 檢查
    （mutation 可測）：註解/字串裡的 needle 不算數。
    js_texts 以物件身分標記哪些 text 是 JS（regex/
    template 掃描規則不同）。"""
    errs = []
    for text, needle, msg in checks:
        js = any(text is t for t in js_texts)
        if not needle_in_code(text, needle, js=js):
            errs.append(f"{prefix}: {msg}（缺 {needle!r}）")
    return errs


def check_arkit_cover_contract():
    """ARKit 遮罩死鎖契約：ARKit 模式不啟動 AVCapture，
    cameraReady 永遠 false，遮罩新鮮度必須分流到 ARFrame
    讀數；session 旗標須 start 捕捉（不可讀即時開關，
    運行中切換會重現死鎖）；佔位讀數不可冒充新鮮。"""
    detector = read("Sources/ARKitWallDetector.swift")
    engine = read("Sources/WarningEngine.swift")
    content = read("App/ContentView.swift")
    checks = [
        (detector, "var isFrameReading: Bool = false",
         "ARKit Reading.isFrameReading 預設必須 false"),
        (engine, "var arWallModeActive: Bool { isRunning && arWallSessionActive }",
         "arWallModeActive 必須讀 session 旗標非即時開關"),
        (engine, "guard isRunning, arWallSessionActive else { return }",
         "handleARWallReading 必須以 session 旗標把關"),
        (content, "? engine.arWallReadingFresh",
         "coverFreshFrameConfirmed 必須對 ARKit 分流新鮮度"),
        (content, "&& engine.arWallTrackingNormal",
         "自動撤遮罩 ARKit 分支必須要求 tracking normal"),
        (content, "ARKit 牆面讀數尚未驗證新鮮",
         "降級理由必須有 ARKit 分流文案"),
    ]
    for e in needle_errors(checks, "ARKit cover contract"):
        err(e)
    if not needle_in_code(engine, "if reading.isFrameReading"):
        err("ARKit cover contract: 只有 isFrameReading 可刷新新鮮度")
    # planeExtent 大小進雷達契約：寬/高實測值須一路貫穿
    # detector -> engine Obstacle.heightM -> bridge DTO ->
    # bridge.js 牆面薄板，不可退回走廊裁切寬正方體。
    bridge_swift = read("Sources/WebBridge.swift")
    bridge_js = read("WebUI/bridge.js")
    for e in needle_errors([
        (detector, "planeWidthM: planeW, planeHeightM: planeH",
         "Reading 必須帶 planeExtent 寬/高"),
        (engine, "widthM: planeW, heightM: planeH",
         "ARKit Obstacle 必須以 planeExtent 寬/高進雷達"),
        (bridge_swift, "heightM: clampOpt(o.heightM, 0.05, 12, 3)",
         "bridge DTO 必須輸出 heightM"),
        (bridge_js, "h: clamp(o.heightM, 0.15, 3.0), d: 0.15",
         "3D 雷達必須以 planeExtent 寬/高畫牆面薄板（高封頂 3m、厚 0.15）"),
    ], "ARKit planeExtent contract", js_texts=(bridge_js,)):
        err(e)




def check_pip_landscape_contract() -> None:
    """PiP 大尺寸橫式契約（Howard 指定如影片 PiP 滿寬
    橫窗）：preferredContentSize 恰 640×360、上方字體
    提示小字單行（24pt、橫幅至少 40pt），不得退回
    直式 360×640 / 大字 36pt 橫幅。"""
    pip = read("Sources/PiPController.swift")
    for e in pip_landscape_errors(pip):
        err(e)


def pip_landscape_errors(pip: str) -> list:
    """PiP 橫式契約純函式（mutation 可測）：needle 只認
    真程式碼，註解/字串裡的 640×360 不算實作；直式
    360×640 只在真程式碼出現才紅（註解提及不誤紅）。"""
    errs = needle_errors([(pip, needle, msg) for needle, msg in [
        ("preferredContentSize = CGSize(width: 640, height: 360)",
         "PiP 必須大尺寸橫式 640×360"),
        ("bannerLabel.font = .systemFont(ofSize: 24, weight: .heavy)",
         "PiP 上方提示必須小字 24pt"),
        ("bannerLabel.numberOfLines = 1",
         "PiP 上方提示必須單行"),
    ]], "PiP landscape contract")
    if needle_in_code(pip, "CGSize(width: 360, height: 640)"):
        errs.append(
            "PiP landscape contract: 不得退回直式 360×640")
    return errs

def check_side_wall_ransac_contract() -> None:
    """左右側牆深度點雲 RANSAC 契約：濾地板 0.15m、左右
    獨立、延伸>=0.8m、牆距中位數、5 幀平滑、無牆不畫線。"""
    detector = read("Sources/SideWallDetector.swift")
    engine = read("Sources/WarningEngine.swift")
    bridge_swift = read("Sources/WebBridge.swift")
    bridge_js = read("WebUI/bridge.js")
    geometry = read("Sources/Geometry.swift")
    imu = read("Sources/IMUAttitude.swift")
    for e in needle_errors([
        (detector, "var groundClearanceM: Double = 0.15",
         "離地門檻必須集中參數 0.15m"),
        (detector, "var minForwardExtentM: Double = 0.8",
         "延伸門檻必須集中參數 0.8m"),
        (detector, "var smoothingWindow: Int = 5",
         "平滑窗必須集中參數 5 幀"),
        (detector, "sideSign: -1", "左側必須獨立偵測"),
        (detector, "sideSign: 1", "右側必須獨立偵測"),
        (detector, "median(inliers.map { abs($0.lat) })",
         "牆距必須內點橫向距離中位數"),
        (geometry, "func backProject(", "幾何必須提供反投影"),
        (engine, "SideWallDetector.detect(",
         "engine 必須呼叫側牆偵測"),
        (engine, "sideWallTracker.update(",
         "engine 必須經 5 幀平滑"),
        (bridge_swift, "var sideWalls: SideWallsDTO",
         "bridge DTO 必須輸出 sideWalls"),
        (bridge_js, '"左牆"', "雷達必須標左牆"),
        (bridge_js, '"右牆"', "雷達必須標右牆"),
        (bridge_js, "m 參考", "側牆距離必須標參考值"),
        # IMU 姿態修正契約
        (detector, "var imuUpdateHz: Double = 30",
         "IMU 更新率參數必須集中且 >=30Hz"),
        (detector, "var imuMaxTiltDeg: Double = 45",
         "傾斜上限參數必須集中 45 度"),
        (detector, "var imuMaxPairingSec: Double = 0.10",
         "IMU 配對容許誤差參數必須集中"),
        (detector, "eff.prepared()",
         "側牆點雲必須經 pitch/roll 旋轉轉世界座標"),
        (imu, "func rotateCameraPoint",
         "IMU 旋轉矩陣必須定義在 IMUAttitude"),
        (imu, "enum CaptureOrientation",
         "相機/IMU 軸向必須可設定轉換"),
        (geometry, "func cameraPoint(",
         "幾何必須提供相機系原始點出口"),
        (engine, "AttitudeCorrection.pair(",
         "engine 必須做 IMU 時間戳配對/內插"),
        (engine, "imuUpdateHz",
         "motion 更新率必須讀集中參數"),
        (bridge_swift, "var attitudeStatus: String",
         "bridge DTO 必須輸出姿態狀態標註"),
        (bridge_js, "姿態不穩", "畫面必須標姿態不穩"),
        (bridge_js, "未修正", "畫面必須標未修正"),
        # 走路速度主介面顯示契約
        (bridge_swift, "var walkSpeedMps: Double?",
         "bridge DTO 必須輸出量測步速"),
        (bridge_swift, "var walkSpeedSource: String",
         "bridge DTO 必須輸出步速來源"),
        (engine, "var displayWalkSpeed",
         "engine 必須提供步速顯示新鮮度裁決"),
        # 拆 needle：$("speedChip") 含引號會觸發
        # keep_strings，整串塞進 JS 字串即可假綠；程式碼
        # 骨架 $( 與 id 字串分開驗，骨架走剔字串掃描。
        (bridge_js, "$(", "主介面必須以 $( 取 DOM"),
        (bridge_js, '"speedChip"', "主介面必須顯示走路速度膠囊"),
        (bridge_js, "量測中", "自動步速未量測必須誠實標示"),
    ], "side-wall RANSAC contract", js_texts=(bridge_js,)):
        err(e)


def _strip_swift_comments_and_strings(text: str) -> str:
    """剔除 Swift 註解與字串內容（保留換行與程式碼）。

    禁止式掃描用：註解/字串裡的 halfWidth*2 不誤紅，
    字串裡的 //（URL）不誤吞後續程式碼；巢狀區塊
    註解、多行字串、字串內插（內插程式碼保留、
    其中巢狀字串再剔除）皆處理。"""
    out = []
    # stack: (kind, aux)；code 的 aux 為內插括號深度，
    # None 為一般程式碼；block 的 aux 為巢狀深度。
    stack = [("code", None)]
    i, n = 0, len(text)
    while i < n:
        kind, aux = stack[-1]
        c = text[i]
        two = text[i:i + 2]
        if kind == "line":
            if c == "\n":
                stack.pop()
                out.append(c)
            else:
                out.append(" ")
            i += 1
            continue
        if kind == "block":
            if two == "/*":
                stack[-1] = ("block", aux + 1)
                out.append("  ")
                i += 2
            elif two == "*/":
                out.append("  ")
                i += 2
                if aux == 1:
                    stack.pop()
                else:
                    stack[-1] = ("block", aux - 1)
            else:
                out.append("\n" if c == "\n" else " ")
                i += 1
            continue
        if kind in ("string", "mlstring"):
            if kind == "mlstring" \
                    and text[i:i + 3] == '"""':
                out.append("   ")
                i += 3
                stack.pop()
                continue
            if two == "\\(":
                out.append("  ")
                i += 2
                stack.append(("code", 1))
                continue
            if c == "\\" and i + 1 < n:
                out.append(" \n" if text[i + 1] == "\n"
                           else "  ")
                i += 2
                continue
            if kind == "string" and c == '"':
                out.append(" ")
                i += 1
                stack.pop()
                continue
            if kind == "string" and c == "\n":
                # 未閉合字串：復原為程式碼，不吞後文。
                out.append(c)
                i += 1
                stack.pop()
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        # code
        if two == "//":
            stack.append(("line", None))
            out.append("  ")
            i += 2
            continue
        if two == "/*":
            stack.append(("block", 1))
            out.append("  ")
            i += 2
            continue
        if text[i:i + 3] == '"""':
            stack.append(("mlstring", None))
            out.append("   ")
            i += 3
            continue
        if c == '"':
            stack.append(("string", None))
            out.append(" ")
            i += 1
            continue
        if aux is not None:
            if c == "(":
                stack[-1] = ("code", aux + 1)
            elif c == ")":
                if aux == 1:
                    stack.pop()
                    out.append(" ")
                    i += 1
                    continue
                stack[-1] = ("code", aux - 1)
        out.append(c)
        i += 1
    return "".join(out)


# measuredWidthM/widthM 賦值（: 或 =，含跨行）右側
# 240 字元內出現 halfWidth*2 / 2*halfWidth（含
# halfWidthM 與成員存取）即安全直徑冒充實測寬度。
# 窗口以 ; 與下一個 measuredWidthM/widthM 標籤截斷，
# 不跨語句誤紅。
_MEASURED_HALF_WIDTH_RE = re.compile(
    r"\b(?:measuredWidthM|widthM)\s*[:=](?!=)"
    r"(?:(?!\b(?:measuredWidthM|widthM)\s*[:=])[^;]){0,240}?"
    r"(?:\b\w*[Hh]alfWidth\w*\s*\*\s*2(?:\.0)?\b"
    r"|\b2(?:\.0)?\s*\*\s*(?:\w+\.)*\w*[Hh]alfWidth\w*)",
    re.DOTALL)


def measured_width_half_width_errors(file_texts: dict) -> list:
    """全 Sources 掃描（mutation 可測）：禁止以
    halfWidth*2 安全直徑賦值 measuredWidthM/widthM。
    舊版只查 WarningEngine 子字串，落差候選在
    DepthEstimator 的同式賦值漏檢（v1.27 FAIL1）。"""
    errs = []
    for rel, text in sorted(file_texts.items()):
        code = _strip_swift_comments_and_strings(text)
        for m in _MEASURED_HALF_WIDTH_RE.finditer(code):
            line = code.count("\n", 0, m.start()) + 1
            errs.append(
                f"{rel}:{line} assigns measuredWidthM/"
                "widthM from halfWidth*2 safety diameter "
                "(measured width must be a real lat span "
                "or nil)")
    return errs


def check_tracking_filter_contract() -> None:
    """追蹤三層契約（needle 查原始碼；行為鏡像測試
    ci/test_tracking_filter.py 已進本地 workflow static
    gate，workflow scope 未推前 static_checks 不要求
    run 行，見 WORKFLOW_RUN_REQUIRED deferred 註解）：
    Kalman 預測框進 IoU 關聯、遲滯觸發/取消接線且
    cancel 參數不被 predict 遮蔽、距離 MA 與前景中位數、
    三幀數熱更新參數預設 5/3/5。"""
    tf = read("Sources/TrackingFilter.swift")
    engine = read("Sources/WarningEngine.swift")
    depth = read("Sources/DepthEstimator.swift")
    hot = read("Sources/HotUpdate.swift")
    for e in needle_errors([
        (tf, "struct BoxKalmanFilter", "缺框 Kalman"),
        (tf, "struct WarningHysteresis", "缺警告遲滯狀態機"),
        (tf, "struct DistanceMovingAverage", "缺距離移動平均"),
        (engine, "predictedBox(at: now)",
         "IoU 關聯必須用 Kalman 預測框"),
        (engine, "hysteresisImmediate",
         "遲滯必須有 danger 豁免"),
        (engine, "max(snap.hot.predictMissFrames,",
         "cancel 參數不可被 predict 遮蔽"),
        (engine, "track.distMA.push(d)", "距離必須入移動平均窗"),
        (depth, "let foreground = samples.filter {",
         "框內深度必須前景中位數（p35 錨點切前景子集）"),
        (depth, "return foreground[foreground.count / 2]",
         "框內深度必須取前景子集中位數"),
        (hot, '"predictMissFrames": 5', "預測幀預設必須 5"),
        (hot, '"warningTriggerFrames": 3', "觸發幀預設必須 3"),
        (hot, '"warningCancelFrames": 5', "取消幀預設必須 5"),
    ], "tracking filter contract"):
        err(e)


def check_unknown_wall_contract() -> None:
    """右牆維修 A+B+C-lite 契約（needle 查原始碼；
    行為鏡像 ci/test_unknown_wall.py 已進本地 workflow
    static gate，workflow scope 未推前 static_checks
    不要求 run 行，見 WORKFLOW_RUN_REQUIRED deferred
    註解——先要求會使遠端舊 workflow 紅）：
    A 縱向側平面 TierA/B 側擋旗標貫穿
    DepthEstimator->WarningEngine（TierB 亦依
    latMed 符號設旗標防中央導向穿牆；只擋該側
    閃避、不進 degraded/不擋綠）；B measuredWidthM
    與安全半寬分離（全 Sources 禁止 halfWidth*2
    賦值 measuredWidthM/widthM，落差候選用 bin
    實測 lat 跨度）、DTO
    safetyHalfWidthM/widthTruncated、bridge.js/PiP
    三軸薄盒同表；C-lite 決策區間 latLoM/latHiM 與
    latLoOff/latHiOff 貫穿 tuple。"""
    depth = read("Sources/DepthEstimator.swift")
    engine = read("Sources/WarningEngine.swift")
    bridge_swift = read("Sources/WebBridge.swift")
    bridge_js = read("WebUI/bridge.js")
    pip = read("Sources/PiPController.swift")
    for e in needle_errors([
        (depth, "var sidePlaneBlockedLeft: Bool = false",
         "UnknownScanResult 必須帶 TierA/B 左側旗標"),
        (depth, "var sidePlaneBlockedRight: Bool = false",
         "UnknownScanResult 必須帶 TierA/B 右側旗標"),
        (depth, "var minLat = Double.infinity",
         "落差 bin 必須記錄實測 lat 下界"),
        (depth, "var maxLat = -Double.infinity",
         "落差 bin 必須記錄實測 lat 上界"),
        (depth, "measuredWidthM: dropMeasuredWidthM",
         "落差實測寬度必須用 bin lat 跨度"),
        (depth, "depthP95 - depthP05 >= 1.2",
         "側平面 forward 延伸門檻必須 1.2m"),
        (depth, "slope <= 0.12",
         "側平面 lat 斜率門檻必須 0.12"),
        (depth, "innerEdge > 0.75",
         "TierA innerEdge 門檻必須 0.75m"),
        (depth, "var measuredWidthM: Double? = nil",
         "UnknownObstacle 必須帶實測寬度"),
        (depth, "var latLoM: Double? = nil",
         "UnknownObstacle 必須帶決策區間下界"),
        (depth, "var latHiM: Double? = nil",
         "UnknownObstacle 必須帶決策區間上界"),
        (engine, "unknownSidePlaneBlockedLeft",
         "engine 必須保存 TierA/B 左側狀態"),
        (engine, "unknownSidePlaneBlockedRight",
         "engine 必須保存 TierA/B 右側狀態"),
        (engine, "effectiveSidePlaneBlockedLeft",
         "TierA/B 必須只在 avoidDirection 處 OR 擋側"),
        (engine, "cached.measuredWidthM",
         "快取發出 widthM 必須用實測寬度"),
        (engine, "coast.measuredWidthM",
         "coast 發出 widthM 必須用實測寬度"),
        (engine, "latLoOff: Double?",
         "Obstacle/tuple 必須帶決策區間偏移"),
        (bridge_swift, "var safetyHalfWidthM: Double? = nil",
         "DTO 必須輸出安全半寬（明確 null）"),
        (bridge_swift, "var widthTruncated: Bool? = nil",
         "DTO 必須輸出寬度截斷旗標（明確 null）"),
        (bridge_js, "function thinBoxDims(o)",
         "bridge.js 必須有三軸薄盒尺寸表"),
        (bridge_js, "h: 1.25, d: 0.30",
         "unknown 薄盒必須 h=1.25、d=0.30"),
        (bridge_js, "h: 1.55, d: 0.55",
         "vehicle 薄盒必須 h=1.55、d=0.55"),
        (bridge_js, "eye = [0, 10.0, 2.8]",
         "雷達相機高度必須維持 10m"),
        (pip, "static func thinBoxDims",
         "PiP 必須同步三軸薄盒尺寸表"),
        (pip, "var superClassRaw: String",
         "PiP 必須帶超類別供薄盒封頂"),
        (pip, "var safetyHalfWidthM: Double? = nil",
         "PiP 必須帶安全半寬畫不確定帶"),
    ], "unknown-wall contract", js_texts=(bridge_js,)):
        err(e)
    # TierB 亦須設側擋旗標（v1.27 FAIL2）：TierA 與
    # TierB 各一處賦值，少一處即中央 TierB 可導向穿牆。
    depth_code = _strip_code_comments(depth,
                                      keep_strings=False)
    for flag in ("sidePlaneBlockedLeft = true",
                 "sidePlaneBlockedRight = true"):
        if depth_code.count(flag) < 2:
            err(f"unknown-wall contract: {flag} 必須在 "
                "TierA 與 TierB 各設一次（依 latMed 符號）")
    # 全 Sources 掃描 halfWidth*2 式實測寬度賦值
    # （註解/字串剔除後比對，見 helper）。
    sources = {
        str(p.relative_to(ROOT)): p.read_text(
            encoding="utf-8", errors="replace")
        for p in sorted((ROOT / "Sources").rglob("*.swift"))
    }
    if not sources:
        err("unknown-wall contract: Sources 無 Swift 檔，"
            "halfWidth*2 掃描不可假綠")
    for e in measured_width_half_width_errors(sources):
        err(f"unknown-wall contract: {e}")
    if needle_in_code(bridge_js, "g.cube(", js=True):
        err("unknown-wall contract: 雷達不得退回正方體 g.cube")


def check_corridor_60cm_contract() -> None:
    """走廊總寬 60cm 契約（Howard 2026-12-20）：半寬
    0.3m 單一來源 GroundGeometry，物體決策區間進入
    ±0.3m 線內才算進走廊提示；bridge.js 藍帶封頂
    60cm（舊殼 payload ±0.6 不得蓋回），PiP/ARKit/
    Depth/WebBridge 全同步。任一漂移即紅。"""
    geo = read("Sources/Geometry.swift")
    engine = read("Sources/WarningEngine.swift")
    depth = read("Sources/DepthEstimator.swift")
    bridge_swift = read("Sources/WebBridge.swift")
    bridge_js = read("WebUI/bridge.js")
    pip = read("Sources/PiPController.swift")
    arkit = read("Sources/ARKitWallDetector.swift")
    for e in needle_errors([
        (geo, "static let corridorWidthM: Double = 0.6",
         "走廊總寬必須 0.6m"),
        (geo, "static let corridorHalfWidthM: Double = corridorWidthM / 2",
         "走廊半寬必須由總寬推導（0.3m）"),
        (geo, "static let coverageHalfWidthM: Double = 0.6",
         "盲區/綠燈覆蓋半寬必須維持 0.6m 不連帶放寬"),
        (bridge_js, "var CORRIDOR_HALF = 0.3;",
         "bridge.js 藍帶半寬必須 0.3m"),
        (bridge_js, "return Math.min(raw, CORRIDOR_HALF);",
         "bridge.js 必須封頂舊殼 payload 走廊"),
        (bridge_js, "藍帶60cm",
         "雷達圖例必須標示藍帶 60cm"),
        (pip, "GroundGeometry.corridorWidthM * scale",
         "PiP 走廊寬必須用 60cm 常數"),
        (arkit, "GroundGeometry.corridorHalfWidthM - simd_dot",
         "ARKit 走廊裁切必須用半寬常數"),
        (depth, "corridorHalfM: Double = GroundGeometry.corridorHalfWidthM",
         "DepthEstimator 預設走廊必須用半寬常數"),
        (bridge_swift, "corridorHalfM: GroundGeometry.corridorHalfWidthM",
         "payload corridorHalfM 必須用半寬常數"),
    ], "corridor-60cm contract", js_texts=(bridge_js,)):
        err(e)
    # WarningEngine 走廊判定不得退回寫死 ±0.6
    for bad in ("<= 0.6 && hi >= -0.6",
                "intervalHi >= -0.6, intervalLo <= 0.6",
                "corridorHalfM: 0.6",
                "abs($0) <= 0.95"):
        if needle_in_code(engine, bad):
            err(f"corridor-60cm contract: WarningEngine "
                f"殘留舊走廊門檻 {bad!r}")
    engine_code = _strip_code_comments(engine,
                                       keep_strings=False)
    if engine_code.count(
            "GroundGeometry.corridorHalfWidthM") < 10:
        err("corridor-60cm contract: WarningEngine 走廊判定"
            "必須普遍引用半寬常數")


def check_road_filter_contract() -> None:
    """前方車路過濾契約（Howard 2026-12-21＋第19項矩陣
    ＋台灣組）：機車不能走的不顯示（motorway 全刪、
    motorroad=yes），行人專用無機車證據不顯示，不為
    bus=yes 開例外。access 階層最特定者決定、unknown
    不覆蓋、條件標籤逐向＋同階層生效＋基本時段評估、
    尺寸條件不排除；單 layer -1/0/1、level 0/1、
    covered=arcade 不排除，bridge/tunnel 強證據仍排除；
    cycleway/path+motorcycle=designated、track/
    pedestrian+motor_vehicle=yes、road 納入。正規化後
    判定；QL 查 relation 路面與帶限制的父 relation，
    regex 不分大小寫、容忍多 token/連字號變體，條件型
    highway 以機車證據過濾查詢。QL 與 accept 同步。"""
    road = _strip_code_comments(
        read("Sources/RoadAhead.swift"))
    if "motorway" in road:
        err("RoadAhead 不得含 motorway（高速公路不顯示）")
    for needle in ('"access", "vehicle", "motor_vehicle", "motorcycle"',
                   "motorcycleGeneral", "conditionalEntries",
                   "conditionalActiveAllow", "conditionState",
                   "condRank >= bestRank",
                   "groundLevel", "normalizedTags",
                   "mergeFilterTags", "relationIsRoad",
                   "highwayTokenAcceptable",
                   'rel(bw.roads)', '"\\(roadRe)",i',
                   # parse/relation 組：父 relation 收緊
                   # multipolygon、成員 way tags 查表、膨脹
                   # 降級 way-only、截斷 incomplete 降 waiting
                   'rel(bw.roads)["type"~"^ *multipolygon *$",i]',
                   # 成員 way tags 查表：.roads 集合由
                   # around 半徑查詢建立，幾何由 .roads
                   # out geom 輸出、成員 tags 另以
                   # way(r.roads) out tags 輸出（set 語意
                   # 去重、不重複輸出幾何）；三段一併鎖，
                   # 不得退回無集合來源的 way 查詢。
                   ")->.roads;",
                   ".roads out geom qt;",
                   "way(r.roads); out tags qt;",
                   "relationInheritsRestrictions(",
                   "shouldDegradeToWayOnly(",
                   "degradedWayOnlyCooldownS = 300.0",
                   "maxRelationElements = 128",
                   # duplicate merge 新簽名（member
                   # indexByKey 跨重複 merge 重用、
                   # elementKey 供 invalid 元素隔離）；
                   # 合併後 element 仍須過
                   # acceptNormalized 才進候選：way／
                   # relation／member 三路排除 guard
                   # 一併綁定，被排除者不進候選。
                   "mergedElement(\n                    existing, el, elementKey: key,\n                    indexByKey: &index)",
                   "guard RoadAhead.acceptNormalized(ntags)",
                   "RoadAhead.acceptNormalized(rtagsN),",
                   "guard memberOk else { continue }",
                   "incompleteNoRoad",
                   "wayTagsById[",
                   "trunk[ _-]+link", "living[ _-]+street",
                   "(^|;) *(cycleway|path) *(;|$)",
                   "(^|;) *(track|pedestrian) *(;|$)",
                   "(^|;) *designated *(;|$)",
                   "(^|;) *yes *(;|$)",
                   "motor[-_ ]?cycle", "motor[ _-]vehicle",
                   "area[:_-]highway",
                   '"living_street","service","road"',
                   '"arcade"',
                   '("layer", [-1.0, 0.0, 1.0])',
                   '("level", [0.0, 1.0])',
                   '$0 != "unknown"'):
        if needle not in road:
            err(f"RoadAhead accept 缺排除 {needle}")
    # footway/steps 無機車證據例外，不得進白名單/QL；
    # cycleway/path/pedestrian 只准條件型（證據把關，
    # 上方 needle 已驗 QL 證據過濾與 accept 判定存在）
    for ped in ("footway", "steps"):
        if f'"{ped}"' in road:
            err(f"RoadAhead 白名單/QL 不得含行人專用 {ped}")
    if 'tags["bus"]' in road:
        err("RoadAhead 不得為 bus=yes 開例外")
    if "elements.prefix(p.maxElements)" in road:
        err("RoadAhead parse 不得 prefix 截斷 elements"
            "（relation 吃 way 額度假判 noRoad）")
    if '"(^|;) *(trunk[ _-]+link|trunk|' not in road:
        err("RoadAhead QL 必須含 trunk/trunk-link 變體"
            "且不含 motorway")


def check_road_width_contract() -> None:
    """前方車路預設路寬契約（Howard 2026-12-21）：原預設與
    法規下限推估取最大值；lanes×法規車道寬與預設取大；
    width 真值優先。數值漂移即紅。第12項：單位解析＋
    1.8–60m 範圍驗證取代 clamp 25、est_width 同量級
    驗證、來源欄位（State/DTO/log/文案）不得消失。
    路寬組修復：oneway 本身不減半（須分隔標籤/圓環
    或 oneway+車道數證據，減半下限 4.5）、est 收緊
    0.5–2 倍且 lanes 優先不得窄於候選、實測相對
    檢查 0.25–5 倍、範圍單位繼承＋全形正規化、
    車道數等級上限。"""
    road = _strip_code_comments(
        read("Sources/RoadAhead.swift"))
    for needle in ('case "trunk": return 13',
                   'case "primary": return 12',
                   'case "secondary": return 10',
                   'case "tertiary": return 7',
                   'case "unclassified", "service": return 5.6',
                   'case "residential": return 4.5',
                   'case "living_street": return 4',
                   'case "trunk_link": return 6.5',
                   'case "primary_link": return 6',
                   'case "secondary_link": return 5',
                   'case "tertiary_link": return 4.5',
                   'case "trunk", "trunk_link": return 3.25',
                   'max(byLanes, fallback)',
                   'static func parseLengthM',
                   'static func normalizeFullwidth',
                   'static func isSingleCarriageway',
                   'singleCarriageway: Bool',
                   'max(base / 2, 4.5)',
                   'static func maxLanes(highway: String)',
                   'totalLanes(tags: tags, highway: highway)',
                   'widthEstimateWithSource',
                   'reference * 0.25', 'reference * 5',
                   'reference * 0.5', 'reference * 2',
                   'byLanes == nil || w >= reference',
                   'maxPlausibleWidthM = 60.0',
                   'minPlausibleWidthM = 1.8',
                   'maxPlausibleLanes = 16',
                   'enum WidthSource',
                   'var widthSource: String?',
                   'widthSourceSummary'):
        if needle not in road:
            err(f"RoadAhead 路寬契約缺 {needle}")
    # keep_strings 拆驗：case "trunk": return 13 含引號，
    # 整串塞進 Swift 字串字面量即可假綠。剔字串後骨架
    # case<空白/逗號>: return <值> 必須是真程式碼；
    # 標籤與值配對仍由上列 keep_strings needle 把關，
    # 兩者皆須過（殘留：骨架與標籤不在同一 case 的
    # 極端拼湊擋不住，列殘留不假裝全覆蓋）。
    road_code = _strip_code_comments(
        read("Sources/RoadAhead.swift"), keep_strings=False)
    for value in ("13", "12", "10", "7", "5.6", "4.5", "4",
                  "6.5", "6", "5", "3.25"):
        if not re.search(r"case[\s,]+:\s*return "
                         + re.escape(value) + r"\b",
                         road_code):
            err(f"RoadAhead 路寬 case 骨架缺 return {value}"
                "（字串冒充不算實作）")
    # clamp 25 靜默低估寬路不得回歸（註解提及除外，
    # 只查實際 clamp 形狀）
    for bad in ('min(max(w, 2), 25)', 'max(byLanes, fallback), 2.5), 25'):
        if bad in road:
            err(f"RoadAhead 路寬 clamp25 回歸 {bad!r}")
    bridge = _strip_code_comments(
        read("Sources/WebBridge.swift"),
        keep_strings=False)
    for needle in ('var widthSource: String?',
                   'var nearestWidthM: Double?'):
        if needle not in bridge:
            err(f"WebBridge 路寬來源欄位缺 {needle}")


def check_hot_parameter_single_source_contract() -> None:
    """熱更新參數單一來源/統一驗證契約（第30項前半）：
    預設只在 HotUpdater.parameterDefaults 一表（消費端
    不得重寫字面預設/fallback、幀數預設不得脫節）、整組
    驗證只走 rejectedParameterKeys（manifest/引擎不得
    自寫較弱跨參數檢查）、Detector 標籤挑選讀熱門檻
    不繞過、說明文案 TTC 秒數讀生效參數不寫死。"""
    hot = read("Sources/HotUpdate.swift")
    engine = read("Sources/WarningEngine.swift")
    detector = read("Sources/Detector.swift")
    bridge_swift = read("Sources/WebBridge.swift")
    bridge_js = read("WebUI/bridge.js")
    index = read("WebUI/index.html")
    for e in needle_errors([
        (hot, "static func rejectedParameterKeys(",
         "缺統一整組驗證入口 rejectedParameterKeys"),
        (hot, "rejectedParameterKeys(\n            from: manifest.parameters)",
         "manifest 驗證必須走統一入口"),
        (engine, "HotUpdater.rejectedParameterKeys(",
         "引擎套用必須走統一驗證入口"),
        (engine, "self.init(HotUpdater.defaultParameters)",
         "HotParameters 預設必須源自 defaultParameters"),
        (engine, "vehicleThreshold: snap.hot.vehicleNightThreshold",
         "detectBatch 必須傳入生效車輛門檻"),
        (engine, "personThreshold: snap.hot.personThreshold",
         "detectBatch 必須傳入生效行人門檻"),
        (detector, "vehicleThreshold: vehicleThreshold",
         "Detector 標籤挑選必須用傳入熱門檻"),
        (bridge_swift, "hotParameters.dangerTtcSeconds",
         "payload TTC 必須讀生效熱參數"),
        (bridge_js, 'isNum(p.dangerTtcSeconds)',
         "bridge 文案必須讀 payload TTC"),
        (index, 'id="dangerTtcVal"',
         "說明表 danger TTC 必須為動態欄位"),
        (index, 'id="cautionTtcVal"',
         "說明表 caution TTC 必須為動態欄位"),
    ], "hot parameter single-source contract"):
        err(e)
    # 禁止回歸形狀：消費端字面 fallback/幀數字面預設/
    # 引擎自寫 TTC 倒置弱檢查/文案寫死預設秒數。
    for label, text, banned in [
        ("WarningEngine", engine, 'parameterDefaults["'),
        ("WarningEngine", engine, "predictMissFrames: Int ="),
        ("WarningEngine", engine, "warningTriggerFrames: Int ="),
        ("WarningEngine", engine, "warningCancelFrames: Int ="),
        ("WarningEngine", engine,
         "next.dangerTtcSeconds >= next.cautionTtcSeconds"),
        ("Detector", detector, "superClass == .vehicle ? 0.55"),
        ("index.html", index, "約1.8秒內撞上"),
        ("index.html", index, "約3秒內"),
    ]:
        if banned in text:
            err("hot parameter single-source contract: "
                f"{label} 不得重現硬編碼 {banned!r}")


# ----------------------------------------------------------------
# 鏡像漂移安全門檻（第27項後半，範圍以便宜為限）：
# Python 鏡像測試手刻常數與 Swift 脫節時，鏡像照樣綠、
# 真機行為已變。此處解析 Swift static let 數值與下表
# 逐鍵比對（容差 1e-9，只吸收 binary64 表示誤差）；
# 改名/刪常數/解析不到即紅，不 skip。優先 road
# enter/exit/hold、tracking 幀數預設、深度錨定係數；
# sidewall/unknown 其餘常數接受殘留（見 CI.md 退場）。
# 表值 = Swift 現行值（2026-12-21 實讀）；改 Swift
# 安全常數必須同步改表與鏡像，否則 gate 紅——這正是
# 要的摩擦。深度錨定係數在 Swift 是函式內字面量（非
# static let），以錨定 regex 抽取，抽不到即紅。
MIRROR_SWIFT_CONSTANTS = {
    # (檔案, static let 名): 期望值
    ("Sources/RoadAhead.swift", "roadEnterM"): 9.5,
    ("Sources/RoadAhead.swift", "roadExitM"): 10.5,
    ("Sources/RoadAhead.swift", "roadHoldS"): 3.0,
    ("Sources/RoadAhead.swift", "queryRadiusM"): 30.0,
    ("Sources/RoadAhead.swift", "displayRoadM"): 10.0,
    ("Sources/RoadAhead.swift", "visionRangeM"): 6.0,
    ("Sources/RoadAhead.swift", "corridorHalfM"): 0.9,
    ("Sources/RoadAhead.swift", "centerlineMinOverlapM"): 0.5,
    ("Sources/RoadAhead.swift",
     "centerlineExitOverlapM"): 0.25,
    ("Sources/RoadAhead.swift", "onRoadEnterDepthM"): 0.3,
    ("Sources/RoadAhead.swift", "sideHintMinAreaM2"): 0.25,
    ("Sources/RoadAhead.swift", "sideHintExitAreaM2"): 0.05,
    ("Sources/RoadAhead.swift", "miterLimitRatio"): 2.5,
    ("Sources/RoadAhead.swift", "queryMinIntervalS"): 12.0,
    ("Sources/RoadAhead.swift",
     "queryMinIntervalFloorS"): 8.0,
    ("Sources/RoadAhead.swift", "cacheTTLS"): 300.0,
    ("Sources/RoadAhead.swift", "freshnessWindowS"): 6.0,
    ("Sources/HotUpdate.swift",
     "minimumRoadExitEnterGapM"): 0.5,
    ("Sources/HotUpdate.swift",
     "minimumCautionDangerGapSeconds"): 0.8,
    ("Sources/HotUpdate.swift",
     "minimumCautionDangerRatio"): 1.4,
}
# HotUpdate parameterDefaults 字典值（tracking 幀數 +
# road 預設）：字典形狀解析，缺鍵即紅。
MIRROR_PARAMETER_DEFAULTS = {
    "predictMissFrames": 5,
    "warningTriggerFrames": 3,
    "warningCancelFrames": 5,
    "dangerTtcSeconds": 1.8,
    "cautionTtcSeconds": 3.0,
    "roadEnterM": 9.5,
    "roadExitM": 10.5,
    "roadHoldS": 3,
    "roadQueryRadiusM": 30,
    "roadQueryMinIntervalS": 12,
}
# 深度錨定（anchorRelativeDepth 內字面量）：regex 抽
# 數值逐鍵比對。注意 ci/test_depth_direction.py 鏡像
# tol/keep 比例已與 Swift 漂移（鏡像 max(0.04, mad*4)、
# keep>=0.35；Swift min(max(0.03, mad*3.5), 0.08)、
# keep>=0.5）——下表以 Swift 為準，鏡像修正屬殘留，
# 不在此假裝鏡像已同步。
MIRROR_DEPTH_ANCHOR = [
    (r"samples\.count >= (\d+)", 200, "anchor min samples"),
    (r"invRange > ([0-9.]+)", 0.15, "anchor invRange floor"),
    (r"keep\.count >= (\d+)", 120, "anchor keep floor"),
    (r"\(([0-9.]+)\.\.\.50\)\.contains\(a\)", 0.0005,
     "anchor a lower bound"),
    (r"\(-1\.0\.\.\.([0-9.]+)\)\.contains\(b\)", 0.5,
     "anchor b upper bound"),
    (r"let tol = min\(max\(([0-9.]+), mad \* ([0-9.]+)\), "
     r"([0-9.]+)\)", (0.03, 3.5, 0.08), "anchor tol clamp"),
    (r"Double\(keep\.count\) >= Double\(samples\.count\)"
     r" \* ([0-9.]+)", 0.5, "anchor keep ratio"),
]


def _swift_number(expr: str):
    """Swift 數值字面量（可含 _ 與 a * b）求值；失敗回 None。"""
    expr = expr.replace("_", "").strip()
    if not re.fullmatch(r"[0-9.]+(?:\s*\*\s*[0-9.]+)?", expr):
        return None
    value = 1.0
    for part in expr.split("*"):
        value *= float(part)
    return value


def mirror_constant_errors(texts: dict) -> list:
    """Swift 安全常數 vs Python 常數表逐鍵比對（mutation
    可測：改值/改名/刪常數必紅，不 skip）。texts:
    {相對路徑: 內容}。容差 1e-9 明示。"""
    errs = []
    stripped = {}
    for (rel, name), expected in MIRROR_SWIFT_CONSTANTS.items():
        text = texts.get(rel, "")
        if rel not in stripped:
            stripped[rel] = _strip_code_comments(
                text, keep_strings=False)
        m = re.search(
            r"static let " + re.escape(name)
            + r"(?:\s*:\s*[A-Za-z]+)?\s*=\s*"
            r"([0-9][0-9_.]*(?:\s*\*\s*[0-9][0-9_.]*)?)",
            stripped[rel])
        value = _swift_number(m.group(1)) if m else None
        if value is None:
            errs.append(
                f"mirror constant {rel} {name} not found "
                "(renamed/deleted/unparseable; mirror tests "
                "would silently drift, so this is red, "
                "not skipped)")
        elif abs(value - expected) > 1e-9:
            errs.append(
                f"mirror constant {rel} {name}={value} != "
                f"table {expected} (tol 1e-9; update Swift, "
                "this table and the python mirror together)")
    hot = _strip_code_comments(
        texts.get("Sources/HotUpdate.swift", ""))
    defaults_at = hot.find("parameterDefaults")
    defaults = hot[defaults_at:defaults_at + 2000] \
        if defaults_at >= 0 else ""
    for key, expected in MIRROR_PARAMETER_DEFAULTS.items():
        m = re.search(r'"' + re.escape(key)
                      + r'"\s*:\s*([0-9.]+)', defaults)
        if not m:
            errs.append(
                f"mirror parameterDefaults {key} not found "
                "(deleted/renamed; tracking/road defaults "
                "must stay pinned)")
        elif abs(float(m.group(1)) - expected) > 1e-9:
            errs.append(
                f"mirror parameterDefaults {key}="
                f"{m.group(1)} != table {expected} (tol 1e-9)")
    depth = _strip_code_comments(
        texts.get("Sources/DepthEstimator.swift", ""),
        keep_strings=False)
    anchor_at = depth.find("func anchorRelativeDepth")
    anchor = depth[anchor_at:anchor_at + 12000] \
        if anchor_at >= 0 else ""
    for pattern, expected, label in MIRROR_DEPTH_ANCHOR:
        m = re.search(pattern, anchor)
        if not m:
            errs.append(
                f"mirror depth {label} not found "
                f"({pattern!r}; renamed/reshaped anchor "
                "coefficient must be re-pinned, not skipped)")
            continue
        got = tuple(float(g) for g in m.groups())
        want = expected if isinstance(expected, tuple) \
            else (float(expected),)
        if len(got) != len(want) or any(
                abs(g - w) > 1e-9 for g, w in zip(got, want)):
            errs.append(
                f"mirror depth {label}={got} != table "
                f"{want} (tol 1e-9)")
    return errs


def check_mirror_constants() -> None:
    texts = {rel: read(rel) for rel in (
        "Sources/RoadAhead.swift", "Sources/HotUpdate.swift",
        "Sources/DepthEstimator.swift")}
    for e in mirror_constant_errors(texts):
        err(e)


# 揭露文案契約（22/23/26 便宜指名項）：前方車路開啟時
# 座標送 Overpass，主畫面/說明不得無條件宣稱不上傳；
# 座標例外（5 位小數、Overpass、開關預設關）必須在場。
# VO/標籤覆蓋不假裝，列殘留。
DISCLOSURE_REQUIRED = (
    "前方車路", "Overpass", "小數 5 位", "預設關")
DISCLOSURE_FORBIDDEN = (
    "座標永不上傳", "絕不上傳", "完全不上傳",
    "任何資料不上傳", "不上傳任何資料", "座標不上傳。")


def disclosure_errors(index_html: str) -> list:
    errs = []
    for needle in DISCLOSURE_REQUIRED:
        if needle not in index_html:
            errs.append(
                f"disclosure: WebUI/index.html missing "
                f"{needle!r} (road-ahead coordinate "
                "exception must stay disclosed)")
    for bad in DISCLOSURE_FORBIDDEN:
        if bad in index_html:
            errs.append(
                f"disclosure: WebUI/index.html claims "
                f"{bad!r} unconditionally, but road-ahead "
                "sends 5-decimal coordinates to Overpass "
                "when enabled")
    return errs


def _swift_func_body(text: str, signature: str) -> str:
    """取 signature 後第一個 { 起的配對大括號 body
    （註解/字串剔除後掃描，字串內大括號不誤配）。"""
    code = _strip_code_comments(text, keep_strings=False)
    idx = code.find(signature)
    if idx < 0:
        return ""
    start = code.find("{", idx)
    if start < 0:
        return ""
    depth = 0
    for i in range(start, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return code[start:i + 1]
    return ""


def check_launch_model_load_contract() -> None:
    """F1+v1.42 啟動全黑閃退契約：prepare/start 主
    執行緒不同步 loadModels（全背景 dispatchModelLoad）；
    冷啟動只允許一條模型載入路徑——prepare 啟動安全
    載入 interfaceOnly、不退 cpuOnly、未確認下載元件
    不 smoke 不 confirm，介面 ready/停止偵測後序列化
    重載完整 smoke 確認；staging smoke 冷啟動閘門未開
    不跑，服役載入與 staging 共用 compile 閘門序列化；
    首幀前主執行緒零重活（CLLocationManager/RoadAhead
    rate-limit/WebDiagnostics 快照皆 lazy 首幀後啟用）；
    sceneCover 只在曾 active 後蓋；原生框框灰底首幀非黑。
    殼變更先記 attempted 落盤（crash 下次 quarantine），
    lease 主執行緒不等待，啟動耗時 log 齊備。"""
    engine = read("Sources/WarningEngine.swift")
    store = read("Sources/ModelStore.swift")
    detector = read("Sources/Detector.swift")
    depth = read("Sources/DepthEstimator.swift")
    content = read("App/ContentView.swift")
    app = read("App/PedestrianApp.swift")
    shared_loc = read("Sources/SharedLocation.swift")
    road = read("Sources/RoadAhead.swift")
    diag = read("Sources/WebDiagnostics.swift")
    for name, sig in (("prepare", "func prepare()"),
                      ("start", "func start()")):
        body = _swift_func_body(engine, sig)
        if not body:
            err(f"launch model-load contract: {name} body "
                "not found (contract cannot pass blind)")
        elif "loadModels(" in body:
            err(f"launch model-load contract: {name} must "
                "not synchronously call loadModels on the "
                "main thread (dispatchModelLoad background)")
    for e in needle_errors([
        (engine, 'dispatchModelLoad(origin: "prepare",',
         "prepare 首次載入必須背景派工"),
        (engine, "startupSafe: true",
         "prepare 首次載入必須啟動安全（interfaceOnly/"
         "不退 cpuOnly/未確認不 smoke）"),
        (engine, 'dispatchModelLoad(origin: "start")',
         "start 未 ready 必須背景補派工不堵主執行緒"),
        (engine, "DispatchQueue.global(qos: .utility).async",
         "模型載入必須 utility 背景佇列"),
        (engine, "interfaceOnly: downloaded.isConfirmed(.detector)",
         "detector 已確認元件可免 smoke（啟動安全輪另以"
         " || startupSafe 全 interfaceOnly）"),
        (engine, "interfaceOnly: downloaded.isConfirmed(.depth)",
         "depth 已確認元件可免 smoke（啟動安全輪另以"
         " || startupSafe 全 interfaceOnly）"),
        (engine, "allowCPUOnlyFallback: !startupSafe",
         "啟動安全輪不退 cpuOnly 重試"),
        (engine, "deferredSmokeConfirm",
         "未確認元件啟動不 confirm、記延後 smoke 待辦"),
        (engine, "func noteInterfaceReadyForModelWork(",
         "介面 ready/停止偵測後才開延後模型工作"),
        (engine, "func activateAfterFirstFrame()",
         "首幀後啟用重活入口"),
        (engine, "ModelStore.withModelCompileGate",
         "服役載入與 staging smoke 共用 compile 閘門"),
        (store, "func allowDeferredModelWork(",
         "staging 冷啟動閘門開啟入口"),
        (store, "guard isDeferredModelWorkAllowed else",
         "staging smoke/重試冷啟動閘門未開不跑"),
        (content, "engine.noteInterfaceReadyForModelWork()",
         "bridge ready 開延後模型工作閘門"),
        (content, "engine.activateAfterFirstFrame()",
         "onAppear 後 async 首幀後啟用"),
        (content, "guard hasBeenActive else { return }",
         "sceneCover 只在曾 active 後蓋，冷啟動不誤蓋"),
        (app, ".background(Color(red: 0.784, green: 0.800,",
         "WindowGroup 原生框框灰底首幀非黑"),
        (shared_loc, "private var managerStorage: CLLocationManager?",
         "CLLocationManager lazy 建立不進 init"),
        (road, "func activateIfNeeded()",
         "RoadAheadService 延後啟用（rate-limit/廣播）"),
        (diag, "func activateIfNeeded()",
         "WebDiagnostics 快照還原延後啟用"),
        (diag, "guard activated, pendingPersistTask == nil",
         "WebDiagnostics 啟用前不落盤覆寫舊快照"),
        (engine, '"prepare timing prepareMs=',
         "prepare 返回耗時必須進診斷 log"),
        (engine, '"model load timing origin=',
         "背景載入耗時/ready 時間必須進診斷 log"),
        (engine, '"first frame timing',
         "首幀耗時必須進診斷 log"),
        (store, "lastConfirmedShellKey",
         "殼試用必須記錄最後確認殼版號"),
        (store, "shellUnproven",
         "殼變更未確認元件必須先記 attempted"),
        (store, "selected.confirmedMask",
         "confirmedMask 必須由標記後 trial 狀態推導"),
        (store, "Thread.isMainThread ? 0 : 0.5",
         "shared lease 主執行緒不等待、背景有界等待"),
        (detector, "interfaceOnly: Bool = false",
         "detector load 預設必 smoke"),
        (detector, "if !interfaceOnly,",
         "detector smoke 僅 interfaceOnly 可跳"),
        (depth, "interfaceOnly: Bool = false",
         "depth load 預設必 smoke"),
        (depth, 'smokeSkipped=confirmedOrBundled"',
         "depth 免 smoke 必須明示不冒充 liveness"),
        # v1.54 compute 分流鎖定：偵測 GPU、深度 ANE
        # （Howard 指定互換；註解提及不算，須真程式碼）。
        # 只鎖首選存在、不禁退路（PiP 背景退路另案）。
        (detector, ".cpuAndGPU",
         "v1.54 偵測首選 computeUnits 必須含 GPU 路徑"),
        (depth, ".cpuAndNeuralEngine",
         "v1.54 深度首選 computeUnits 必須含 ANE 路徑"),
    ], "launch model-load contract"):
        err(e)
    if needle_in_code(store, "interfaceOnly"):
        err("launch model-load contract: ModelStore "
            "staging smoke must never pass interfaceOnly "
            "(unconfirmed packages always smoke)")


def check_disclosure_contract() -> None:
    for e in disclosure_errors(read("WebUI/index.html")):
        err(e)


# ----------------------------------------------------------------
# A 寄生 discovery（過渡保護）：main() 在 Linux 全跑
# ci/test_*.py，manifest 檔名集合對照（刪檔/改名即紅）、
# sorted 逐檔傳播 exit code、缺檔/空集合即紅、子程序
# env REQUIRE_NODE=1（node 缺席不得 skip 假綠）+
# 遞迴旗標防 test 內再跑 static_checks main 無限遞迴。
# 平台條件寫死程式：只在 Linux 跑，macOS（Darwin）
# 跳過避免雙跑吃 timeout（macOS job 已有 Swift harness
# 與 preflight）；不接受 env 開關繞過——env 只能防遞迴，
# 不能關閉 discovery。本地 gate 統一
# `python3 ci/static_checks.py`。
# numpy：2026-12-21 本地量測 python3 有 numpy 1.26.4，
# sidewall 全跑、不例外；CI ubuntu job 已釘 numpy。
# 若未來環境無 numpy，sidewall 會紅（誠實紅，不假裝
# 覆蓋），屆時才評估例外+退場條件。
# 退場：workflow 可推後改單一步驟+required，移除寄生
# （見 WORKFLOW_RUN_REQUIRED 註解）。遠端舊 workflow
# 沒跑 static_checks，寄生在可推前只保護本地。
# hotupdate 測試同屬 local gate（workflow 亦跑）：discovery
# 一併全跑，刪檔/改名同樣紅，不只靠 workflow run 行。
HOTUPDATE_TEST_MANIFEST = [
    "test_hotupdate.py",
    "test_model_pack.py",
]
# 最低數量門檻：manifest 本身被縮小（連同刪檔）也要紅，
# 不能靠改 manifest 把覆蓋縮到零還綠。
MIN_CI_TESTS = 9
MIN_TOTAL_TESTS = 11
# 每檔子程序 timeout（秒）：hang 住的測試不得把 gate
# 拖到 job timeout 才以誤導訊息紅。
DISCOVERY_TIMEOUT_SECONDS = 240
TEST_MANIFEST = [
    "test_bridge_contract.py",
    "test_ci_static.py",
    "test_depth_direction.py",
    "test_hidden_degraded_display.py",
    "test_pdr.py",
    "test_road_ahead.py",
    "test_shared_location.py",
    "test_sidewall_imu.py",
    "test_tracking_filter.py",
    "test_unknown_wall.py",
    "test_webdiagnostics_privacy.py",
]
_DISCOVERY_ENV_FLAG = "STATIC_CHECKS_DISCOVERY_CHILD"


def discovery_plan(names, system: str, env_flag: str,
                   hotupdate_names=None):
    """discovery 決策（mutation 可測）：回 (run, errors)。
    names = ci/ 下實際 test_*.py 檔名集合；
    hotupdate_names = hotupdate/ 下實際 test_*.py（None =
    呼叫端未提供，只判 ci 部分；run_test_discovery 必傳）。
    run 為 (目錄, 檔名) 清單，ci 在前、hotupdate 在後。"""
    if system != "Linux":
        return [], []
    if env_flag:
        return [], []
    errs = []
    if len(TEST_MANIFEST) < MIN_CI_TESTS or \
            len(TEST_MANIFEST) + len(HOTUPDATE_TEST_MANIFEST) \
            < MIN_TOTAL_TESTS:
        errs.append(
            "test discovery: manifest shrunk below minimum "
            f"(ci {len(TEST_MANIFEST)}/{MIN_CI_TESTS}, total "
            f"{len(TEST_MANIFEST) + len(HOTUPDATE_TEST_MANIFEST)}"
            f"/{MIN_TOTAL_TESTS}); shrinking the manifest "
            "must fail, not silently drop coverage")
    if not names:
        errs.append(
            "test discovery: no ci/test_*.py found; an "
            "empty gate must fail, not pass")
        return [], errs
    missing = [n for n in TEST_MANIFEST if n not in names]
    extra = sorted(set(names) - set(TEST_MANIFEST))
    if missing:
        errs.append(
            f"test discovery: manifest tests missing "
            f"{missing} (deleted/renamed test file must "
            "fail the gate, not silently shrink coverage)")
    if extra:
        errs.append(
            f"test discovery: unlisted test files {extra} "
            "(add to TEST_MANIFEST so deletion is caught)")
    run = [("ci", n) for n in sorted(names)]
    if hotupdate_names is not None:
        h_missing = [n for n in HOTUPDATE_TEST_MANIFEST
                     if n not in hotupdate_names]
        h_extra = sorted(
            set(hotupdate_names) - set(HOTUPDATE_TEST_MANIFEST))
        if h_missing:
            errs.append(
                "test discovery: hotupdate manifest tests "
                f"missing {h_missing} (deleted/renamed "
                "hotupdate test must fail the local gate)")
        if h_extra:
            errs.append(
                "test discovery: unlisted hotupdate test "
                f"files {h_extra} (add to "
                "HOTUPDATE_TEST_MANIFEST so deletion is caught)")
        run += [("hotupdate", n)
                for n in sorted(hotupdate_names)]
    if len(run) < MIN_TOTAL_TESTS and hotupdate_names is not None:
        errs.append(
            f"test discovery: only {len(run)} tests found, "
            f"below minimum {MIN_TOTAL_TESTS}")
    return run, errs


def run_test_discovery() -> int:
    """Linux 全跑 ci/test_*.py；回非零 exit 數。"""
    ci_dir = ROOT / "ci"
    names = sorted(p.name for p in ci_dir.glob("test_*.py"))
    hotupdate_names = sorted(
        p.name for p in (ROOT / "hotupdate").glob("test_*.py"))
    run, errs = discovery_plan(
        names, platform.system(),
        os.environ.get(_DISCOVERY_ENV_FLAG, ""),
        hotupdate_names=hotupdate_names)
    for e in errs:
        err(e)
    if errs:
        return len(errs)
    if not run:
        print("test discovery: skipped on "
              f"{platform.system()} (Linux-only by design; "
              "macOS runs Swift harnesses instead)")
        return 0
    env = dict(os.environ)
    env[_DISCOVERY_ENV_FLAG] = "1"
    env["REQUIRE_NODE"] = "1"
    failures = 0
    for directory, name in run:
        print(f"test discovery: running {directory}/{name}")
        try:
            proc = subprocess.run(
                [sys.executable,
                 str(ROOT / directory / name)],
                cwd=str(ROOT), env=env,
                timeout=DISCOVERY_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            failures += 1
            err(f"test discovery: {directory}/{name} timed "
                f"out after {DISCOVERY_TIMEOUT_SECONDS}s")
            continue
        if proc.returncode != 0:
            # import error / 語法錯誤同樣非零 exit：一律紅，
            # 不得把「跑不起來」當 skip。
            failures += 1
            err(f"test discovery: {directory}/{name} exited "
                f"{proc.returncode} (import/runtime failure "
                "fails the gate, never a skip)")
    return failures


def main() -> int:
    check_workflow()
    check_project()
    check_pip_contract()
    check_weights_lock()
    check_requirements()
    check_export_options()
    check_privacy_and_icon()
    check_diagnostics_retention_contract()
    check_sources_readonly()
    check_verify_script()
    check_hotupdate_state_harness()
    check_hotupdate()
    check_arkit_cover_contract()
    check_pip_landscape_contract()
    check_side_wall_ransac_contract()
    check_unknown_wall_contract()
    check_tracking_filter_contract()
    check_corridor_60cm_contract()
    check_road_filter_contract()
    check_road_width_contract()
    check_hot_parameter_single_source_contract()
    check_mirror_constants()
    check_launch_model_load_contract()
    check_disclosure_contract()
    for w in warnings:
        print(f"::warning::static checks: {w}")
    for e in errors:
        print(f"::error::static checks: {e}")
    if errors:
        print(f"Static checks FAILED ({len(errors)} problem(s))")
        return 1
    # A 寄生：靜態契約過了才跑 discovery（紅了先報契約，
    # 不浪費 test 時間）；discovery 失敗同樣讓 main 紅。
    run_test_discovery()
    for e in errors:
        print(f"::error::static checks: {e}")
    if errors:
        print(f"Static checks FAILED ({len(errors)} problem(s))")
        return 1
    print("Static checks OK (workflow run lines/project/"
          "video PiP background modes + no FEATURE_PIP gate + "
          "pipEnabled/desired default off + no literal "
          "multitasking=true (variable assignment only) + "
          "entitlement gap warned if unverifiable "
          "+ AVKit critical-linked/weights/"
          "privacy/icon/delegate signatures/model-verify script/"
          "hotupdate sync constants incl. minimum/bundled "
          "version sync/seed shape/dist root layout (absent = "
          "fail)/dist-WebUI trio sync + 1200ms/768 contract/"
          "bridge contract tests + public dist repo job in "
          "workflow + hotupdate state machine harness/stub)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
