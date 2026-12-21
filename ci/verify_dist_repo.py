#!/usr/bin/env python3
"""驗公開 dist repo 與本機 hotupdate-dist 一致（P0-12）。

用法：python3 ci/verify_dist_repo.py <dist-repo-checkout> [--local DIR]

背景：裝置抓的是公開 repo Howard4995/pedestrian-alert-dist 的
hotupdate-dist/manifest.json（見 Sources/HotUpdate.swift
defaultManifestURLString），但 CI static gate 驗的是本機 repo 的
hotupdate-dist/。兩邊之間靠人工複製推送：漏推、推舊版、推到一半，
本機全綠、裝置卻抓到舊包或 404，沒有任何自動檢查會紅。

本腳本對公開 dist repo 的 checkout 做兩件事，任一不符 exit 1：
1. verify-dist --post-publish：以本 repo 的 hotupdate/hotupdate.py
   對被服務的 dist 目錄跑 post-publish 稽核（根佈局、簽章以
   殼內公鑰驗證、版號下限 minimumPackVersion 與 bundled 標記、
   參數白名單/範圍；有發布紀錄時被服務版號與 manifest 雜湊
   必須等於紀錄，紀錄落後即紅）。錨點（公鑰/下限/bundled）
   由 hotupdate.py 依自身位置解析 ../Sources/HotUpdate.swift
   與 ../WebUI/version.json，即以「現行殼」的契約驗公開包，
   不是拿公開 repo 自證。candidate 的嚴格 > 上次發布關係是
   發布前本機 verify-dist 的事，不在此重演。
2. 逐 byte 比對：被服務 dist 目錄與本機 hotupdate-dist/ 的
   檔案清單與每個檔案的位元組必須完全相同（多檔/缺檔/內容
   不同/symlink/空目錄差異都紅）。本機那份已由 static gate
   掃過 seed/私鑰與佈局，byte 相等即公開那份同等乾淨。

參數路徑是 dist repo 的 checkout 根目錄（內含 hotupdate-dist/）；
若直接給 dist 目錄本身（含 manifest.json）亦可。兩種形狀同時
成立（根與子目錄都有 manifest）視為歧義直接紅，不猜哪份被服務。

CI 位置：workflow 的 verify-dist-repo job（push main 後 /
schedule / workflow_dispatch），刻意不放 PR gate——PR 尚未
merge、本機 dist 還沒推送到公開 repo，比對必然紅，放 PR 只會
逼人繞過。post-merge/schedule 紅代表公開 repo 與 main 脫節，
修法是把本機 hotupdate-dist/ 同步推送到公開 repo（或反之
查明哪邊才是要發的版），不是改本腳本放行。
"""
import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_LOCAL = ROOT / "hotupdate-dist"
HOTUPDATE_PY = ROOT / "hotupdate" / "hotupdate.py"


def resolve_served_dist(checkout: Path):
    """回 (served_dir, error)：定位被服務的 dist 目錄。

    checkout/hotupdate-dist/ 存在 → 那是被服務的目錄（manifest
    URL 路徑 hotupdate-dist/manifest.json）。否則 checkout 本身
    含 manifest.json → 直接給 dist 目錄的形狀。兩者同時成立
    歧義紅；都不成立紅（checkout 錯 repo/路徑打錯不假綠）。"""
    if not checkout.is_dir():
        return None, (f"dist repo path {checkout} is not a "
                      "directory (checkout missing or wrong path)")
    sub = checkout / "hotupdate-dist"
    sub_ok = sub.is_dir() and not sub.is_symlink()
    root_ok = (checkout / "manifest.json").is_file()
    if sub_ok and root_ok:
        return None, (f"{checkout} has both hotupdate-dist/ and a "
                      "root manifest.json; ambiguous which layout "
                      "is served, refusing to guess")
    if sub_ok:
        return sub, None
    if root_ok:
        return checkout, None
    return None, (f"{checkout} contains neither hotupdate-dist/ "
                  "nor manifest.json; not a dist repo checkout "
                  "(expected Howard4995/pedestrian-alert-dist "
                  "layout)")


def _tree_entries(base: Path):
    """回 (files, dirs, symlinks)：相對路徑集合。symlink 不跟隨，
    單獨列出——被服務目錄出現 symlink 本身就是異常（raw 服務
    不解析 symlink、byte 比對也會被目標內容騙過）。"""
    files, dirs, links = set(), set(), set()
    for path in sorted(base.rglob("*")):
        rel = path.relative_to(base).as_posix()
        if path.is_symlink():
            links.add(rel)
        elif path.is_dir():
            dirs.add(rel)
        elif path.is_file():
            files.add(rel)
        else:
            links.add(rel)  # fifo/socket 等非一般檔，同等拒絕
    return files, dirs, links


def compare_trees(served: Path, local: Path) -> list:
    """逐 byte 比對兩棵 dist 樹，回錯誤清單（空 = 完全相同）。"""
    errs = []
    if not local.is_dir():
        return [f"local dist {local} absent; hotupdate-dist is "
                "declared deployed and must exist in this repo"]
    s_files, s_dirs, s_links = _tree_entries(served)
    l_files, l_dirs, l_links = _tree_entries(local)
    for rel in sorted(s_links):
        errs.append(f"public dist contains symlink/non-regular "
                    f"entry {rel}; served layout must be plain "
                    "files")
    for rel in sorted(l_links):
        errs.append(f"local hotupdate-dist contains symlink/"
                    f"non-regular entry {rel}")
    for rel in sorted(s_files - l_files):
        errs.append(f"public dist has extra file {rel} not in "
                    "local hotupdate-dist (stale file left "
                    "served, or local copy incomplete)")
    for rel in sorted(l_files - s_files):
        errs.append(f"public dist missing {rel} present in local "
                    "hotupdate-dist (release not pushed to the "
                    "public dist repo, devices would 404 or "
                    "fetch a stale pack)")
    for rel in sorted(s_dirs ^ l_dirs):
        side = "public" if rel in s_dirs else "local"
        errs.append(f"directory {rel} present only in {side} "
                    "dist tree")
    for rel in sorted(s_files & l_files):
        s_data = (served / rel).read_bytes()
        l_data = (local / rel).read_bytes()
        if s_data != l_data:
            errs.append(
                f"{rel} differs byte-for-byte: public "
                f"{len(s_data)} bytes sha256="
                f"{hashlib.sha256(s_data).hexdigest()[:16]}… vs "
                f"local {len(l_data)} bytes sha256="
                f"{hashlib.sha256(l_data).hexdigest()[:16]}… "
                "(public dist repo is out of sync with main; "
                "push the local hotupdate-dist/ or investigate "
                "which copy is the intended release)")
    return errs


def _manifest_version(dist: Path):
    """根 manifest 版號（讀不到回 None，不猜）。"""
    try:
        v = json.loads((dist / "manifest.json").read_bytes())
        return v.get("version") if isinstance(v, dict) else None
    except (OSError, ValueError):
        return None


def version_drift_errors(served: Path, local: Path) -> list:
    """三邊版號明示：公開 dist vs 本機 dist 版號不等即紅，
    訊息直接點名兩邊版號（byte 比對只說檔案不同，看不出
    哪邊落後幾版）。主 repo 遠端是第三邊，由 push 同步，
    本腳本在 CI 對 checkout 跑、驗不到遠端，靠 post-merge
    job 紅燈暴露。"""
    sv, lv = _manifest_version(served), _manifest_version(local)
    if sv is None or lv is None:
        return [f"dist version unreadable: public={sv!r} "
                f"local={lv!r} (manifest missing/corrupt on "
                "one side)"]
    if sv != lv:
        return [f"dist version drift: public dist repo serves "
                f"{sv} but local hotupdate-dist is {lv} "
                "(push the newer hotupdate-dist to the lagging "
                "side; devices fetch the public copy)"]
    return []


def run_verify_dist(served: Path) -> list:
    """以本 repo 的 hotupdate.py 對被服務目錄跑 verify-dist
    --post-publish（已服務的 dist 應等於發布紀錄，不是
    candidate 的嚴格大於關係）。"""
    if not HOTUPDATE_PY.is_file():
        return [f"missing {HOTUPDATE_PY}; cannot verify-dist"]
    proc = subprocess.run(
        [sys.executable, str(HOTUPDATE_PY), "verify-dist",
         "--dist", str(served), "--post-publish"],
        capture_output=True, text=True)
    out = (proc.stdout + proc.stderr).strip()
    if out:
        print(out)
    if proc.returncode != 0:
        return [f"verify-dist failed on public dist {served} "
                f"(exit {proc.returncode}); see output above"]
    return []


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify the public dist repo checkout "
                    "against local hotupdate-dist/")
    parser.add_argument(
        "dist_repo",
        help="path to the Howard4995/pedestrian-alert-dist "
             "checkout (or the dist directory itself)")
    parser.add_argument(
        "--local", default=str(DEFAULT_LOCAL),
        help="local hotupdate-dist directory "
             f"(default {DEFAULT_LOCAL})")
    args = parser.parse_args(argv)
    served, error = resolve_served_dist(Path(args.dist_repo))
    if error:
        print(f"::error::verify_dist_repo: {error}")
        return 1
    errs = run_verify_dist(served)
    errs += version_drift_errors(served, Path(args.local))
    errs += compare_trees(served, Path(args.local))
    for e in errs:
        print(f"::error::verify_dist_repo: {e}")
    if errs:
        print(f"Public dist verification FAILED "
              f"({len(errs)} problem(s))")
        return 1
    print(f"Public dist OK: version "
          f"{_manifest_version(served)} at {served} passes "
          f"verify-dist and is byte-identical to local "
          f"{args.local}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
