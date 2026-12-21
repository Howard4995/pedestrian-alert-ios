#!/usr/bin/env python3
"""IPA 結構斷言（打包後、upload 前跑；任一不符 exit 1）。

用法：python3 ci/verify_ipa.py <ipa 路徑> <app 名稱，如 Pedestrian.app>

斷言（unsigned 自簽路徑的結構契約）：
- zip 完整性（testzip 無壞檔）
- 恰好一個 Payload/<App>.app/，Payload 根目錄無散檔、無 __MACOSX、
  無巢狀 .ipa / 第二個 .app
- .app 內必要檔齊全：執行檔（與 .app 同名、具執行位元）、Info.plist、
  Assets.car（icon）、PrivacyInfo.xcprivacy、五顆 .mlmodelc 的
  coremldata.bin + 模型定義 + 權重（最低大小，與 workflow 一致；
  偵測模型為 pipeline 佈局 model0/model.mil + model0/weights/*.bin
  + model1/coremldata.bin（NMS 段），深度為單模型 model.mil +
  weights/weight.bin，舊 espresso 佈局亦接受）、
  WebUI 三檔 + version.json bundle 版號標記（YYYY.MM.DD-<seq>，
  熱更新包 seq>=1 數值比較勝出；標記缺失/格式壞一律拒）
- 無重複 zip entry（同名 entry 後者遮蔽前者，驗到的不是裝到的）、
  無 symlink entry、無絕對路徑/反斜線路徑
- 不含 embedded.mobileprovision（unsigned 產物混入 profile 代表
  打包路徑被改，Howard 自簽時會被誤導）
- IPA 總大小下限（擋空殼/截斷打包；五顆模型權重合計遠大於
  下限，壓縮後仍應遠大於下限）
- 執行檔為 thin arm64 Mach-O（fat/其他架構一律拒：mode==0 無
  unix 權限、fat binary 混入 x86_64 slice 都曾是 false-pass 路徑）、
  LC_BUILD_VERSION platform=iOS/minos=18.0、具執行位元
- Info.plist 契約用 equals 不用 contains：背景模式恰
  [audio, voip]（audio 警告音；voip 供視訊通話型 PiP
  浮窗（相機預覽＋警告橫幅）在背景存活；PiP 運行時開關
  預設關，僅使用者開啟 PiP 且裝置支援多工相機時才啟用
  背景續拍/偵測。非通話宣告 voip 上架審核高風險，自用
  側載前提，上架版須移除 voip 並停用浮窗。unsigned IPA
  無 profile，本驗證無法確認自簽 profile/entitlements
  含 com.apple.developer.avfoundation.multitasking-
  camera-access=true，結尾明示警告、不假綠）、
  方向恰 [Portrait]、裝置恰 [1]，安裝鍵（package type/platform/
  LSRequiresIPhoneOS/launch screen/scene manifest）逐項斷言
- .app 頂層 allowlist：未列名檔案/目錄（嵌入 framework、plug-in、
  熱更新殘留）一律拒，不靠黑名單猜
"""
import hashlib, json, plistlib, re, stat, struct, sys, zipfile
from pathlib import Path

MIN_IPA_BYTES = 5_000_000
# 與 .github/workflows/ios.yml 的 *_WEIGHT_MIN_BYTES env 一致
# （ci/static_checks.py da3_model_contract_errors 交叉比對）。
# DA3 門檻 27MB：bundled 實檔 weight.bin 68,565,888 bytes
# 的約 39%（擋空殼/截斷/LFS pointer；完整性主把關是
# model_hashes.json SHA-256）。故意換模型改大小時須同步
# 本值與 workflow DEPTH_ANYTHING_V3_WEIGHT_MIN_BYTES，
# 不要默默放寬。
MLMODELC_WEIGHT_MIN = {
    "YOLO26n.mlmodelc": 2_000_000,
    "YOLO26nDepth.mlmodelc": 4_000_000,
    "DepthAnythingV2SmallF16.mlmodelc": 20_000_000,
    "DepthAnythingV3Small.mlmodelc": 27_000_000,
    # DepthPro2-B weight.bin 109,173,888 的約 40%。
    "DepthPro2B.mlmodelc": 43_000_000,
    # DepthPro2-S weight.bin 51,437,056 的約 40%。
    "DepthPro2S.mlmodelc": 20_000_000,
}

# .app 頂層 allowlist（執行檔名另以 app 名加入）。*.lproj 允許
# （SWIFT_EMIT_LOC_STRINGS 可能產出）；Frameworks/PlugIns 不在
# 名單：本 app 無嵌入 framework/extension，出現即打包路徑被改。
APP_TOP_LEVEL_ALLOWED = {
    "Info.plist", "PkgInfo", "Assets.car", "PrivacyInfo.xcprivacy",
    "WebUI", "THIRD_PARTY_NOTICES.md",
    "YOLO26n.mlmodelc", "YOLO26nDepth.mlmodelc",
    "DepthAnythingV2SmallF16.mlmodelc",
    "DepthAnythingV3Small.mlmodelc", "DepthPro2B.mlmodelc",
    "DepthPro2S.mlmodelc",
    "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png",
}
WEBUI_ALLOWED = {"index.html", "style.css", "bridge.js",
                 "version.json"}


def macho_errors(data: bytes) -> list:
    """thin arm64 Mach-O 斷言：magic/cputype/filetype/LC_BUILD_VERSION。

    fat（CAFEBABE/CAFEBABF）直接拒：VALID_ARCHS=arm64 的產物不該
    是 fat，fat 代表混入其他 slice 且 minOS 逐 slice 不同，
    只看第一個 slice 會 false-pass。
    """
    errs = []
    if len(data) < 32:
        return [f"executable too small for Mach-O header ({len(data)} bytes)"]
    magic = data[:4]
    if magic in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
        return ["executable is a fat Mach-O; expected thin arm64 only"]
    if magic != b"\xcf\xfa\xed\xfe":  # MH_MAGIC_64 little-endian
        return [f"executable is not 64-bit Mach-O (magic {magic.hex()})"]
    # mach_header_64: magic, cputype, cpusubtype, filetype, ncmds,
    # sizeofcmds, flags, reserved（皆 little-endian uint32）
    _, cputype, _, filetype, ncmds, sizeofcmds, _, _ = struct.unpack(
        "<8I", data[:32])
    if cputype != 0x0100000C:  # CPU_TYPE_ARM64
        errs.append(f"executable cputype={cputype:#x}, expected arm64")
    if filetype != 2:  # MH_EXECUTE
        errs.append(f"executable filetype={filetype}, expected MH_EXECUTE")
    # 走 load commands 找 LC_BUILD_VERSION (0x32)：
    # cmd, cmdsize, platform, minos, sdk, ntools；minos 為
    # major<<16 | minor<<8 | patch。platform 2 = iOS。
    offset, end = 32, min(32 + sizeofcmds, len(data))
    found = None
    for _ in range(ncmds):
        if offset + 8 > end:
            errs.append("truncated Mach-O load commands")
            break
        cmd, cmdsize = struct.unpack_from("<2I", data, offset)
        if cmdsize < 8 or offset + cmdsize > end:
            errs.append("invalid Mach-O load command size")
            break
        if cmd == 0x32 and cmdsize >= 24:
            _, _, platform, minos = struct.unpack_from(
                "<4I", data, offset)
            found = (platform,
                     f"{minos >> 16}.{(minos >> 8) & 0xFF}.{minos & 0xFF}")
        offset += cmdsize
    if found is None:
        errs.append("executable has no LC_BUILD_VERSION")
    elif found[0] != 2 or found[1] not in ("18.0.0",):
        errs.append(
            f"LC_BUILD_VERSION platform/minos={found}, "
            "expected iOS (2) / 18.0")
    return errs


def _weight_errors(infos: dict, weights: str, weight_min: int) -> list:
    """單一權重檔存在且達最低大小（擋截斷/佔位模型）。"""
    winfo = infos.get(weights)
    if winfo is None:
        return [f"missing {weights}"]
    if winfo.file_size < weight_min:
        return [f"{weights} is {winfo.file_size} bytes "
                f"(< {weight_min}); truncated/placeholder model"]
    return []


def mlmodelc_errors(infos: dict, base: str, weight_min: int) -> list:
    """一顆 .mlmodelc 的定義+權重斷言（base 以 / 結尾）。

    三種佈局擇一，定義檔須非空（空檔等於沒有）：
    - 單模型 ML Program：model.mil + weights/weight.bin
    - pipeline（偵測 NMS 烘入的真實佈局）：model0/model.mil +
      model0/weights/*.bin（coremlc 可能命名 weight.bin 或
      0-weight.bin，取最大一檔驗最低大小）+ model1/coremldata.bin
      （NMS 段；缺了等於 pipeline 第二段被砍，輸出契約必壞）
    - 舊 espresso：model.espresso.net/.shape + .weights
    """
    def nonempty(name):
        info = infos.get(base + name)
        return info is not None and info.file_size > 0

    if nonempty("model.mil"):
        return _weight_errors(
            infos, base + "weights/weight.bin", weight_min)
    if nonempty("model0/model.mil"):
        errs = []
        weights_dir = base + "model0/weights/"
        candidates = [
            info for name, info in infos.items()
            if name.startswith(weights_dir)
            and name.endswith(".bin")
            and "/" not in name[len(weights_dir):]]
        if not candidates:
            errs.append(f"missing {weights_dir}*.bin "
                        "(pipeline model0 weights)")
        else:
            biggest = max(candidates, key=lambda i: i.file_size)
            if biggest.file_size < weight_min:
                errs.append(
                    f"{biggest.filename} is {biggest.file_size} "
                    f"bytes (< {weight_min}); "
                    "truncated/placeholder model")
        if not nonempty("model1/coremldata.bin"):
            errs.append(
                f"missing or empty {base}model1/coremldata.bin "
                "(pipeline NMS stage model1)")
        return errs
    if nonempty("model.espresso.net"):
        errs = []
        if not nonempty("model.espresso.shape"):
            errs.append(f"missing {base}model.espresso.shape")
        errs += _weight_errors(
            infos, base + "model.espresso.weights", weight_min)
        return errs
    return [f"missing model definition in {base} "
            "(neither model.mil, pipeline model0/model.mil, "
            "nor model.espresso.net)"]



# .mlmodelc 內允許的相對路徑形狀（廉價子集）：定義/權重/
# coremldata 以外多餘檔案（植入腳本/第二份權重）一律拒。
MLMODELC_ALLOWED_PATTERNS = [
    re.compile(r"^coremldata\.bin$"),
    re.compile(r"^metadata\.json$"),  # Xcode CoreML 編譯標準輸出（模型 metadata）
    re.compile(r"^model\.mil$"),
    re.compile(r"^weights/[^/]+\.bin$"),
    re.compile(r"^model0/model\.mil$"),
    re.compile(r"^model0/weights/[^/]+\.bin$"),
    re.compile(r"^model0/coremldata\.bin$"),
    re.compile(r"^model1/coremldata\.bin$"),
    re.compile(r"^model1/model\.mil$"),
    re.compile(r"^model1/weights/[^/]+\.bin$"),
    re.compile(r"^model\.espresso\.(net|shape|weights)$"),
    re.compile(r"^analytics/coremldata\.bin$"),
    re.compile(r"^model[01]/analytics/coremldata\.bin$"),
]


def mlmodelc_extra_errors(names, prefix: str) -> list:
    """每個 .mlmodelc 內多餘檔案檢查（allowlist 形狀）。"""
    errs = []
    for mlmodelc in MLMODELC_WEIGHT_MIN:
        base = prefix + mlmodelc + "/"
        for n in names:
            if not n.startswith(base) or n == base:
                continue
            rel = n[len(base):]
            if rel.endswith("/"):
                continue
            if not any(pat.match(rel)
                       for pat in MLMODELC_ALLOWED_PATTERNS):
                errs.append(
                    f"unexpected file inside {mlmodelc}: {rel} "
                    "(mlmodelc allowlist; extra payload must "
                    "not ride inside a compiled model)")
    return errs


def webui_hash_errors(zf, infos, prefix: str,
                      webui_dir=None) -> list:
    """IPA 內 WebUI 三檔 + version.json 須與 repo WebUI
    逐位元組相同（hash 比對）：打包時 WebUI 被換舊/混版
    在此紅。repo WebUI 不在旁（獨立驗 IPA）時回一筆
    unverified 錯誤而非假綠——呼叫端在 repo 內跑必有。"""
    if webui_dir is None:
        webui_dir = Path(__file__).resolve().parent.parent / "WebUI"
    errs = []
    for name in sorted(WEBUI_ALLOWED):
        repo_file = webui_dir / name
        info = infos.get(prefix + "WebUI/" + name)
        if info is None:
            continue  # 缺檔已由 required 檢查報錯
        if not repo_file.is_file():
            errs.append(
                f"WebUI/{name} hash unverified: repo copy "
                f"missing at {repo_file}")
            continue
        ipa_hash = hashlib.sha256(
            zf.read(info.filename)).hexdigest()
        repo_hash = hashlib.sha256(
            repo_file.read_bytes()).hexdigest()
        if ipa_hash != repo_hash:
            errs.append(
                f"IPA WebUI/{name} sha256 != repo WebUI/{name} "
                "(bundled UI drifted from source at pack time)")
    return errs


def privacy_info_errors(zf, infos, prefix: str,
                        source=None) -> list:
    """PrivacyInfo.xcprivacy 須可解析且與 repo ci/ 來源
    逐位元組相同；Assets.car 須非空且具 BOMStore magic
    （廉價子集，擋空檔/文字冒充 icon 資產）。"""
    errs = []
    info = infos.get(prefix + "PrivacyInfo.xcprivacy")
    if info is not None and info.file_size:
        data = zf.read(info.filename)
        try:
            plistlib.loads(data)
        except Exception as exc:
            errs.append(
                f"PrivacyInfo.xcprivacy unparseable: {exc}")
        if source is None:
            source = (Path(__file__).resolve().parent
                      / "PrivacyInfo.xcprivacy")
        if not source.is_file():
            errs.append(
                "PrivacyInfo.xcprivacy unverified: repo source "
                f"missing at {source}")
        elif hashlib.sha256(data).hexdigest() != \
                hashlib.sha256(source.read_bytes()).hexdigest():
            errs.append(
                "IPA PrivacyInfo.xcprivacy != ci/PrivacyInfo"
                ".xcprivacy (privacy declaration drifted)")
    assets = infos.get(prefix + "Assets.car")
    if assets is not None and assets.file_size:
        with zf.open(assets.filename) as fh:
            head = fh.read(8)
        # Assets.car 為 BOMStore，magic "BOMStore"。
        if head != b"BOMStore":
            errs.append(
                "Assets.car missing BOMStore magic "
                f"(head={head!r}); not a compiled asset catalog")
    return errs


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: verify_ipa.py <ipa> <AppName.app>")
        return 2
    ipa, app = Path(sys.argv[1]), sys.argv[2]
    errors = []
    if not ipa.is_file():
        print(f"::error::IPA not found: {ipa}")
        return 1
    if ipa.stat().st_size < MIN_IPA_BYTES:
        errors.append(
            f"IPA is {ipa.stat().st_size} bytes (< {MIN_IPA_BYTES}); "
            "suspiciously small for bundled models")
    try:
        zf = zipfile.ZipFile(ipa)
    except zipfile.BadZipFile as exc:
        print(f"::error::IPA is not a valid zip: {exc}")
        return 1
    bad = zf.testzip()
    if bad is not None:
        errors.append(f"corrupt zip entry: {bad}")
    names = zf.namelist()
    seen, seen_lower = set(), set()
    for n in names:
        if n in seen:
            errors.append(f"duplicate zip entry: {n}")
        elif n.lower() in seen_lower:
            errors.append(f"case-insensitive duplicate zip entry: {n}")
        seen.add(n)
        seen_lower.add(n.lower())
        parts = n.split("/")
        if n.startswith("/") or "\\" in n or ".." in parts or "." in parts[:-1]:
            errors.append(f"unsafe path in IPA: {n}")
        if n.endswith("/.DS_Store") or "/._" in n:
            errors.append(f"macOS junk entry in IPA: {n}")
    for info in zf.infolist():
        mode = info.external_attr >> 16
        if stat.S_ISLNK(mode):
            errors.append(f"symlink entry in IPA: {info.filename}")
    prefix = f"Payload/{app}/"
    apps = {n.split("/")[1] for n in names
            if n.startswith("Payload/") and len(n.split("/")) > 1
            and n.split("/")[1].endswith(".app")}
    if apps != {app}:
        errors.append(f"Payload must contain exactly {app}, found {apps}")
    for n in names:
        if n.startswith("__MACOSX/") or "/__MACOSX/" in n:
            errors.append(f"__MACOSX entry in IPA: {n}")
        elif n.endswith(".ipa"):
            errors.append(f"nested IPA in IPA: {n}")
        elif not n.startswith(prefix) and n != "Payload/":
            errors.append(f"entry outside {prefix}: {n}")
    required = [
        prefix + app.removesuffix(".app"),          # 執行檔
        prefix + "Info.plist",
        prefix + "Assets.car",                       # AppIcon
        prefix + "PrivacyInfo.xcprivacy",
        prefix + "YOLO26n.mlmodelc/coremldata.bin",
        prefix + "YOLO26nDepth.mlmodelc/coremldata.bin",
        prefix + "DepthAnythingV2SmallF16.mlmodelc/coremldata.bin",
        prefix + "DepthAnythingV3Small.mlmodelc/coremldata.bin",
        prefix + "DepthPro2B.mlmodelc/coremldata.bin",
        prefix + "DepthPro2S.mlmodelc/coremldata.bin",
        prefix + "WebUI/index.html",
        prefix + "WebUI/style.css",
        prefix + "WebUI/bridge.js",
        prefix + "WebUI/version.json",
    ]
    infos = {i.filename: i for i in zf.infolist()}
    for req in required:
        info = infos.get(req)
        if info is None:
            errors.append(f"missing required entry: {req}")
        elif info.file_size == 0:
            errors.append(f"empty required entry: {req}")
    if prefix + "embedded.mobileprovision" in infos:
        errors.append("embedded.mobileprovision present in unsigned IPA")
    # unsigned 產物不得帶簽名痕跡/簽名資產/原始權重：出現代表打包路徑
    # 被改或資產誤入 bundle，Howard 自簽前必須人看。
    for n in names:
        if "/_CodeSignature/" in n or n.endswith("/CodeResources"):
            errors.append(f"code signature present in unsigned IPA: {n}")
        if n.lower().endswith((".p12", ".pfx", ".mobileprovision",
                               ".provisionprofile", ".p8", ".pem",
                               ".key", ".pt")):
            errors.append(f"signing/weights asset inside IPA: {n}")
    # Info.plist 須可解析且契約正確（只驗存在會放行壞 plist/錯 Bundle ID）。
    plist_info = infos.get(prefix + "Info.plist")
    if plist_info is not None:
        try:
            plist = plistlib.loads(zf.read(plist_info.filename))
        except Exception as exc:
            errors.append(f"Info.plist unparseable: {exc}")
            plist = {}
        # equals 不用 contains：多一個背景模式/方向/裝置都代表
        # project.yml 被改或生成漂移，contains 會放行。
        equals = [
            ("CFBundleIdentifier", "com.howard.pedestrian"),
            ("CFBundleExecutable", app.removesuffix(".app")),
            ("CFBundlePackageType", "APPL"),
            ("CFBundleInfoDictionaryVersion", "6.0"),
            ("MinimumOSVersion", "18.0"),
            ("UIBackgroundModes", ["audio", "voip"]),
            ("UISupportedInterfaceOrientations",
             ["UIInterfaceOrientationPortrait"]),
            ("UIDeviceFamily", [1]),
            ("CFBundleSupportedPlatforms", ["iPhoneOS"]),
            ("LSRequiresIPhoneOS", True),
        ]
        for key, want in equals:
            if plist.get(key) != want:
                errors.append(
                    f"Info.plist {key}={plist.get(key)!r}, "
                    f"expected {want!r}")
        if not plist.get("NSCameraUsageDescription"):
            errors.append("NSCameraUsageDescription missing/empty in IPA")
        if not plist.get("CFBundleDisplayName") \
                and not plist.get("CFBundleName"):
            errors.append("CFBundleDisplayName/CFBundleName missing")
        version = str(plist.get("CFBundleVersion") or "")
        if not version.isdigit() or int(version) <= 0:
            errors.append(
                f"CFBundleVersion={version!r}, expected positive "
                "integer build number")
        short = str(plist.get("CFBundleShortVersionString") or "")
        if not short or not all(p.isdigit() for p in short.split(".")):
            errors.append(
                f"CFBundleShortVersionString={short!r} malformed")
        if "UILaunchScreen" not in plist:
            errors.append("UILaunchScreen missing (launch/install key)")
        scene = plist.get("UIApplicationSceneManifest") or {}
        if scene.get("UIApplicationSupportsMultipleScenes") is not False:
            errors.append(
                "UIApplicationSupportsMultipleScenes must be false, "
                f"got {scene.get('UIApplicationSupportsMultipleScenes')!r}")
        icon = ((plist.get("CFBundleIcons") or {})
                .get("CFBundlePrimaryIcon") or {})
        if icon.get("CFBundleIconName") != "AppIcon":
            errors.append(
                f"CFBundleIconName={icon.get('CFBundleIconName')!r}, "
                "expected 'AppIcon'")
    # WebUI/version.json bundle 標記內容：恰 {"version": ...} 且
    # seq 恰 0（內建版）。標記壞掉時 WebUILoader fail-closed 偏好
    # bundle、熱更新永遠勝不出，必須在 CI 吵而不是真機才發現。
    marker_info = infos.get(prefix + "WebUI/version.json")
    if marker_info is not None and marker_info.file_size:
        try:
            marker = json.loads(zf.read(marker_info.filename))
        except Exception as exc:
            errors.append(f"WebUI/version.json unparseable: {exc}")
            marker = None
        if marker is not None:
            version = marker.get("version") \
                if isinstance(marker, dict) else None
            if not isinstance(marker, dict) \
                    or set(marker) != {"version"} \
                    or not isinstance(version, str) \
                    or not re.fullmatch(
                        r"\d{4}\.\d{2}\.\d{2}-[1-9]\d{0,5}", version):
                errors.append(
                    f"WebUI/version.json={marker!r}, expected "
                    "exactly {'version': 'YYYY.MM.DD-<seq>'}")
    # .app 頂層 allowlist + WebUI 恰四檔（黑名單猜不完外來檔案）。
    allowed_top = APP_TOP_LEVEL_ALLOWED | {app.removesuffix(".app")}
    for n in names:
        if not n.startswith(prefix) or n == prefix:
            continue
        top = n[len(prefix):].split("/")[0]
        if top not in allowed_top and not top.endswith(".lproj"):
            errors.append(f"unexpected entry in .app (allowlist): {n}")
        if n.startswith(prefix + "WebUI/") and n != prefix + "WebUI/":
            rel = n[len(prefix + "WebUI/"):]
            if rel not in WEBUI_ALLOWED:
                errors.append(f"unexpected WebUI entry in IPA: {n}")
    # 執行檔須為 thin arm64 Mach-O、minOS 18.0（macho_errors 解析
    # header + LC_BUILD_VERSION；fat 直接拒，不看第一個 slice 蒙混）。
    exec_info = infos.get(prefix + app.removesuffix(".app"))
    if exec_info is not None:
        with zf.open(exec_info.filename) as fh:
            # header + load commands 在檔頭；讀 1MB 足夠涵蓋
            # sizeofcmds（一般 < 100KB），整檔讀入浪費記憶體。
            head = fh.read(1 << 20)
        errors += [f"IPA executable: {e}" for e in macho_errors(head)]
        # 執行位元：mode==0（打包工具沒寫 unix mode）也是失敗，
        # 不是「不知道就放行」——權限遺失自簽安裝後無法啟動。
        mode = exec_info.external_attr >> 16
        if mode == 0:
            errors.append(
                "executable entry has no unix mode (external_attr=0); "
                "execute bit unverifiable, refusing false-pass")
        elif not stat.S_ISREG(mode):
            errors.append(
                f"executable entry mode {oct(mode)} is not a regular file")
        elif not (mode & 0o111):
            errors.append("executable entry has no execute bit")
    # .mlmodelc 不只 coremldata.bin：定義與權重須在、權重達最低大小
    # （與 workflow bundle 斷言同標準，IPA 單獨驗也要擋空殼模型；
    # 偵測 pipeline 佈局 model0/model.mil+weights+model1 NMS 見
    # mlmodelc_errors）。
    for mlmodelc, weight_min in MLMODELC_WEIGHT_MIN.items():
        errors += mlmodelc_errors(
            infos, prefix + mlmodelc + "/", weight_min)
    errors += mlmodelc_extra_errors(names, prefix)
    errors += webui_hash_errors(zf, infos, prefix)
    errors += privacy_info_errors(zf, infos, prefix)
    if errors:
        for err in errors:
            print(f"::error::IPA structure: {err}")
        return 1
    # unsigned IPA 無 embedded profile，entitlement 無法
    # 在此驗證：明示警告而非假綠。自簽 profile/
    # entitlements 須含 multitasking-camera-access=true，
    # 否則視訊型 PiP 多工相機啟用不了、背景續拍不成立。
    print("::warning::IPA structure: multitasking camera "
          "entitlement NOT verified (unsigned IPA has no "
          "profile); self-signing profile/entitlements "
          "MUST contain com.apple.developer.avfoundation."
          "multitasking-camera-access=true or video-call-"
          "style PiP background continuation will not work")
    print(f"IPA structure OK: {ipa.name} "
          f"({ipa.stat().st_size} bytes, {len(names)} entries, {app})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
