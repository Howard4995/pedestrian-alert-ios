#!/usr/bin/env python3
"""判定變更是否影響 app shell（決定是否跑 macOS build）。

用法（workflow）：EVENT_NAME / BASE_SHA 由 env 傳入，
結果寫 $GITHUB_OUTPUT（無則印 stdout）。

Fail-closed 原則：只有「全部變更都落在安全清單內」才輸出
shell_changed=false 跳過 macOS build；其餘一律 true。
舊版以 `git diff name-only | grep ^(App|Sources|...)/`
判定，有四個漏判：
- rename：name-only 只列新路徑，Sources/X.swift 改名到
  docs/X.txt 就跳過 build（殼少一檔卻不編譯）。
- 非 ASCII 路徑：core.quotepath 預設把中文路徑輸出成
  "Sources/\\344\\270\\255..." 引號八進位，grep 前綴對不上。
- symlink：路徑看起來無害的 symlink 變更（或把檔案換成
  symlink）不觸發 build。
- .gitignore：改忽略規則可藏起 shell 檔/簽名資產，卻被
  當成文件變更跳過。
修法：`git -c core.quotepath=false diff --raw -z
--find-renames --find-copies` 取舊/新 mode、status、舊/新
路徑（-z 不引號、NUL 分隔，中文原樣）；rename/copy 兩端
路徑都判定；symlink/submodule mode、typechange、.git*
檔、未知 status/路徑、空 diff、git 失敗、base 不明——
任何不確定都 shell_changed=true 照跑 build。
安全清單（跳過 build 的唯一出口）：hotupdate-dist/、
hotupdate/ 工具、*.md 文件。static gate 永遠先跑，不受
本判定影響。
"""
import os
import subprocess
import sys

SAFE_PREFIXES = ("hotupdate-dist/", "hotupdate/")
SYMLINK_MODE = "120000"
SUBMODULE_MODE = "160000"
KNOWN_STATUSES = set("AMDRCTUX")


def _path_is_safe(path: str) -> bool:
    """路徑是否確定不影響 shell。任何可疑形狀回 False。"""
    if not path or path.startswith(("/", '"')) or "\\" in path:
        return False
    parts = path.split("/")
    if any(part in ("", ".", "..") for part in parts):
        return False
    # .gitignore/.gitattributes/.gitmodules/.github 等一律
    # 觸發 build：忽略/屬性規則能藏檔或改 checkout 語意。
    if any(part.startswith(".git") for part in parts):
        return False
    if path.startswith(SAFE_PREFIXES):
        return True
    if path.lower().endswith(".md"):
        return True
    return False


def parse_raw_diff(data: bytes):
    """解析 `git diff --raw -z` 輸出。

    回 [(old_mode, new_mode, status, [paths...]), ...]；
    格式不合/非 UTF-8 路徑回 None（呼叫端 fail-closed）。
    rename/copy 的 header 後跟舊、新兩條路徑，其餘一條。
    """
    if not data:
        return []
    fields = data.split(b"\0")
    if fields[-1] == b"":
        fields.pop()
    entries = []
    i = 0
    while i < len(fields):
        header = fields[i].decode("ascii", errors="strict") \
            if _is_ascii(fields[i]) else None
        if header is None or not header.startswith(":"):
            return None
        meta = header[1:].split(" ")
        if len(meta) != 5:
            return None
        old_mode, new_mode, _old_sha, _new_sha, status = meta
        if not status or status[0] not in KNOWN_STATUSES:
            return None
        count = 2 if status[0] in "RC" else 1
        raw_paths = fields[i + 1:i + 1 + count]
        if len(raw_paths) != count:
            return None
        try:
            paths = [p.decode("utf-8") for p in raw_paths]
        except UnicodeDecodeError:
            return None
        entries.append((old_mode, new_mode, status, paths))
        i += 1 + count
    return entries


def _is_ascii(data: bytes) -> bool:
    return all(b < 128 for b in data)


def shell_changed(entries) -> bool:
    """entries 為 parse_raw_diff 結果（None=解析失敗）。

    True=跑 macOS build（預設/不確定）；False 僅當每筆
    變更的每一端路徑都在安全清單、且無 symlink/submodule/
    typechange。空 diff 視為不確定，照跑。
    """
    if not entries:
        return True
    for old_mode, new_mode, status, paths in entries:
        if status[0] not in KNOWN_STATUSES or status[0] in "TUX":
            return True
        if SYMLINK_MODE in (old_mode, new_mode):
            return True
        if SUBMODULE_MODE in (old_mode, new_mode):
            return True
        if not paths or not all(_path_is_safe(p) for p in paths):
            return True
    return False


def decide(event_name: str, base_sha: str, runner=subprocess.run):
    """回 (shell_changed, 說明行清單)。git 任何失敗都 True。"""
    if event_name == "workflow_dispatch" or not base_sha \
            or set(base_sha) == {"0"}:
        return True, ["dispatch or unknown base; building"]
    probe = runner(
        ["git", "cat-file", "-e", f"{base_sha}^{{commit}}"],
        capture_output=True)
    if probe.returncode != 0:
        return True, [f"base {base_sha} unreachable; building"]
    diff = runner(
        ["git", "-c", "core.quotepath=false", "diff", "--raw",
         "-z", "--find-renames", "--find-copies",
         base_sha, "HEAD"],
        capture_output=True)
    if diff.returncode != 0:
        return True, ["git diff failed; building (fail-closed)"]
    entries = parse_raw_diff(diff.stdout)
    if entries is None:
        return True, ["unparseable git diff output; building"]
    lines = ["Changed files:"]
    for _o, _n, status, paths in entries:
        lines.append(f"  {status} {' -> '.join(paths)}")
    changed = shell_changed(entries)
    if not changed:
        lines.append(
            "dist/docs/tooling only; macOS build skipped, "
            "static gate already ran")
    return changed, lines


def main() -> int:
    changed, lines = decide(
        os.environ.get("EVENT_NAME", ""),
        os.environ.get("BASE_SHA", ""))
    for line in lines:
        print(line)
    value = "true" if changed else "false"
    print(f"shell_changed={value}")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as fh:
            fh.write(f"shell_changed={value}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
