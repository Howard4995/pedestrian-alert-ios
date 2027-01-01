# Kaggle interactive cell: DA3 dual-T4 + VINS-Mono spatial memory.
# Paste into existing notebook da3-dual-t4-model, Run All.
# No Save Version, no API push. 20-min idle watchdog stops kernel.
# Dataset (private howard1114995/pedestrian-vins-bundle) is preferred for
# bundle code, DA3 weights, wheels and a prebuilt vinsd (+ its non-system
# .so libs, see vinsd-manifest.json); every dataset step is guarded and
# falls back to the previous download/apt/build path on any mismatch.
# A successful apt+build harvests vinsd to /kaggle/working/
# vinsd-harvest.tar.gz for upload into that private dataset, so the next
# session can skip apt+compile (~295s of the measured 355.7s startup).
import glob, hashlib, importlib, importlib.util, json, os, platform, re, shlex, shutil, subprocess, sys, tarfile, time, urllib.request

_T0 = time.monotonic()
_T_LAST = _T0
def _phase(name):
    global _T_LAST
    _now = time.monotonic()
    print(f"STARTUP_T phase={name} seconds={_now - _T_LAST:.1f}", flush=True)
    _T_LAST = _now

# fix2 bundle not uploaded yet: set BUNDLE_URL after upload
# (sha pin below is the local tar). Empty = download path
# fails closed with a clear error; dataset path unaffected.
BUNDLE_URL = ""
BUNDLE_SHA256 = "d6358d01d10f54adfcc8acc86193293dd589d95e4022006ab14e0bce8ab111e0"
EXPECTED_BUNDLE_VERSION = "cgm10hz-pose-fix2-volatility-20261231"
# Pinned fix2 integrity (verified against local dataset-staging, which
# matches vins-bundle-cgm10hz-pose-fix2-volatility.tar.gz). The
# dataset carries no whole-bundle hash, so pin each code file's
# (size, sha256); any missing/empty/mismatched file -> download path.
EXPECTED_BUNDLE_FILES = {
    "modules/jupyter_adapter.py": (30590, "5d61331ff97eeaa2486393f0040787cc437230802672e013003165d4cca636ba"),
    "modules/spatial_memory.py": (86881, "bdf6068233bdd8c16b28b9d392a144fa4c5466db3b390af811f4ebef32c0c181"),
    "modules/depth.py": (31020, "17d1d278ca8a59751864c71c089d85460e2452d4340d371f9469ca4fc7fd552d"),
    "modules/pipeline.py": (15548, "f164e1385102622ca1089e7fd3d29ccc8358b3cdd9e1f80702f016fe9667f166"),
    "modules/voxel_memory.py": (37360, "153ad3b764edab97dd3dffd6c6baa3fd015825faff8fdb5a6d8801a9c719be8b"),
    "modules/pose_transform.py": (26922, "e72e5d773a1ad0e829373e38a45832b5cd2425ebe85c4221faf238e7f42f8d06"),
    "modules/protocol.py": (18045, "9b1de03e9105572c25ae249cba792dc203697c52ba8f92992e0e3934138b3d1b"),
    "modules/fusion.py": (17940, "d53e9b047cc2aaff67416a45d21319a7c53ce75b50d255df6193338ff4dbb379"),
    "modules/projection.py": (12813, "db8a803d18cc1f8236666b64a663fa88ca1e8b549a02ef964999cc909d34a413"),
    "modules/h264.py": (3786, "db98b5386d634bb998e3f09dee24f070517b46e8dc56a2f2e6a37c898b5e4bb3"),
    "sidecar/CMakeLists.txt": (3190, "259b2ba453e5aeee18430169f734110da0eb0745f7e531f759a20c721df37073"),
    "sidecar/main.cpp": (24252, "d4082f4d768770f99bed1e38f71c275faed72bcf63df6fa3385a3bebf89162e2"),
    "sidecar/bridge.cpp": (1228, "4bb04d8529a46f93122ed7e2e0854a1d458600da67fecec38c736155c309d75f"),
    "sidecar/bridge.h": (776, "192ffb3fce4138318d3039ed655b88f6e8711a391a568e4b554b73de291722bc"),
    "vins-mono-ceres22.patch": (6617, "09177c9ee3ff69a7f0188d8bc149257db1fb269720bc00a7c5f895335e73f30f"),
}
# Pinned DA3 weights/config (from dataset manifest + staging config);
# the dataset's own manifest is not trusted on its own.
EXPECTED_MODEL_SHA256 = "bbea5b0b3ee389849cffa7ddae89de064a90abd2b055fc5aa99aac68db324776"
EXPECTED_CONFIG_SHA256 = "a336f3e76fe375aaae17a9aed9130c9f2aa061535d317ec57dcb2f1f02e1dd53"
HF_DA3_MODEL = "depth-anything/DA3METRIC-LARGE"
WORK = "/kaggle/working/vins-cache"
os.makedirs(WORK, exist_ok=True)
print("PROBE", subprocess.run("id; cat /etc/os-release | head -2; nproc; which g++ cmake git",
      shell=True, capture_output=True, text=True).stdout, flush=True)
_phase("probe")

def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def _read_version(ds):
    try:
        with open(os.path.join(ds, "BUNDLE_VERSION.txt")) as f:
            return f.read().strip()
    except Exception:
        return ""

def _find_dataset():
    # Prefer /kaggle/input/pedestrian-vins-bundle, but tolerate nested
    # mount variants (e.g. .../datasets/<owner>/<slug> or a doubled slug)
    # by searching /kaggle/input for BUNDLE_VERSION.txt / part-00.
    exact = "/kaggle/input/pedestrian-vins-bundle"
    candidates = {exact} if os.path.isdir(exact) else set()
    try:
        for root, dirs, files in os.walk("/kaggle/input"):
            if root.count(os.sep) - "/kaggle/input".count(os.sep) >= 4:
                dirs[:] = []
            if "BUNDLE_VERSION.txt" in files or \
                    "model.safetensors.part-00" in files:
                candidates.add(root)
    except Exception:
        pass
    def score(ds):
        s = 1 if ds == exact else 0
        if _read_version(ds) == EXPECTED_BUNDLE_VERSION:
            s += 4
        if os.path.isfile(os.path.join(ds, "model.safetensors.part-00")):
            s += 2
        if os.path.isdir(os.path.join(ds, "modules")) and \
                os.path.isdir(os.path.join(ds, "sidecar")):
            s += 2
        return s
    if not candidates:
        return None
    return max(sorted(candidates), key=score)

_ds = None
try:
    _ds = _find_dataset()
except Exception as _e:
    print("DATASET_SKIP find failed", type(_e).__name__, flush=True)
_ds_version = _read_version(_ds) if _ds else ""

def _try_dataset_bundle():
    # Copy only bundle code, never the whole dataset (weights/wheels
    # stay in /kaggle/input). Only the expected fix2 version may run;
    # a pinned older dataset must never silently run the old backend.
    if not _ds or _ds_version != EXPECTED_BUNDLE_VERSION:
        if _ds_version:
            print("BUNDLE_SKIP dataset old version", _ds_version, flush=True)
        return False
    for _rel, (_size, _sha) in EXPECTED_BUNDLE_FILES.items():
        _path = os.path.join(_ds, _rel)
        try:
            _ok = os.path.isfile(_path) and \
                os.path.getsize(_path) == _size and _size > 0 and \
                _sha256_file(_path) == _sha
        except Exception:
            _ok = False
        if not _ok:
            print("BUNDLE_SKIP dataset bad/missing", _rel, flush=True)
            return False
    try:
        for _name in ("modules", "sidecar"):
            shutil.copytree(os.path.join(_ds, _name),
                            os.path.join(WORK, _name), dirs_exist_ok=True)
        for _name in ("vins-mono-ceres22.patch", "BUNDLE_VERSION.txt"):
            shutil.copy2(os.path.join(_ds, _name), os.path.join(WORK, _name))
    except Exception as _e:
        print("BUNDLE_SKIP dataset copy failed", type(_e).__name__, _e, flush=True)
        return False
    print("BUNDLE_OK dataset " + EXPECTED_BUNDLE_VERSION, flush=True)
    return True

if not _try_dataset_bundle():
    if not BUNDLE_URL:
        raise RuntimeError(
            "fix2 bundle not in dataset and BUNDLE_URL unset: "
            "update private dataset (modules/, BUNDLE_VERSION.txt, "
            "vinsd-manifest bundle_version) or upload "
            "vins-bundle-cgm10hz-pose-fix2-volatility.tar.gz and "
            "set BUNDLE_URL")
    bundle = os.path.join(WORK, "vins-bundle.tar.gz")
    urllib.request.urlretrieve(BUNDLE_URL, bundle)
    digest = hashlib.sha256(open(bundle, "rb").read()).hexdigest()
    assert digest == BUNDLE_SHA256, f"bundle sha256 mismatch {digest}"
    with tarfile.open(bundle) as t:
        t.extractall(WORK)
    _version = open(os.path.join(WORK, "BUNDLE_VERSION.txt")).read().strip()
    assert _version == EXPECTED_BUNDLE_VERSION, _version
    print("BUNDLE_OK download", _version, flush=True)
_phase("bundle")

def _try_dataset_model():
    # Reassemble model.safetensors from root parts part-00..06 into a
    # writable dir, verify per-part + whole-file sha256, copy config.
    # Any mismatch/missing piece -> None -> HF download fallback.
    if not _ds:
        return None
    try:
        parts = [os.path.join(_ds, f"model.safetensors.part-{i:02d}")
                 for i in range(7)]
        config_src = os.path.join(_ds, "da3metric-large-config.json")
        manifest = os.path.join(_ds, "model.safetensors.sha256")
        parts_manifest = os.path.join(_ds, "model.safetensors.parts.sha256")
        for p in parts + [config_src, manifest]:
            if not os.path.isfile(p):
                print("MODEL_SKIP dataset missing", os.path.basename(p),
                      flush=True)
                return None
        expected = open(manifest).read().split()[0].strip().lower()
        if expected != EXPECTED_MODEL_SHA256:
            print("MODEL_SKIP dataset manifest != pinned model sha256",
                  flush=True)
            return None
        if _sha256_file(config_src) != EXPECTED_CONFIG_SHA256:
            print("MODEL_SKIP dataset config sha256 mismatch", flush=True)
            return None
        with open(config_src) as _f:
            _cfg = json.load(_f)
        _net = _cfg["config"]["net"]
        _head = _cfg["config"]["head"]
        if not (_cfg.get("model_name") == "da3metric-large"
                and _cfg["config"]["__object__"]["name"]
                    == "DepthAnything3Net"
                and _net["__object__"]["name"] == "DinoV2"
                and _net.get("name") == "vitl"
                and _net.get("out_layers") == [4, 11, 17, 23]
                and _head["__object__"]["name"] == "DPT"
                and _head.get("dim_in") == 1024
                and _head.get("output_dim") == 1
                and _head.get("features") == 256
                and _head.get("out_channels") == [256, 512, 1024, 1024]):
            print("MODEL_SKIP dataset config fields mismatch", flush=True)
            return None
        part_expected = {}
        if os.path.isfile(parts_manifest):
            for line in open(parts_manifest):
                fields = line.split()
                if len(fields) >= 2:
                    part_expected[os.path.basename(fields[1])] = \
                        fields[0].strip().lower()
        model_dir = os.path.join(WORK, "da3metric-large")
        os.makedirs(model_dir, exist_ok=True)
        model_path = os.path.join(model_dir, "model.safetensors")
        # Same-session rerun: reuse an already reassembled, verified file.
        if os.path.isfile(model_path) and \
                _sha256_file(model_path) == expected:
            shutil.copy2(config_src, os.path.join(model_dir, "config.json"))
            print("MODEL_OK dataset cached", model_dir, flush=True)
            return model_dir
        tmp_path = model_path + ".tmp"
        whole = hashlib.sha256()
        with open(tmp_path, "wb") as out:
            for part in parts:
                part_hash = hashlib.sha256()
                with open(part, "rb") as f:
                    for chunk in iter(lambda: f.read(8 << 20), b""):
                        out.write(chunk)
                        whole.update(chunk)
                        part_hash.update(chunk)
                want = part_expected.get(os.path.basename(part))
                if want and part_hash.hexdigest() != want:
                    raise ValueError("part sha256 mismatch "
                                     + os.path.basename(part))
        if whole.hexdigest() != expected:
            raise ValueError("model sha256 mismatch " + whole.hexdigest())
        os.replace(tmp_path, model_path)
        shutil.copy2(config_src, os.path.join(model_dir, "config.json"))
        print("MODEL_OK dataset", model_dir, flush=True)
        return model_dir
    except Exception as _e:
        print("MODEL_SKIP dataset failed", type(_e).__name__, _e, flush=True)
        try:
            os.remove(os.path.join(WORK, "da3metric-large",
                                   "model.safetensors.tmp"))
        except Exception:
            pass
        return None

_da3_model = _try_dataset_model() or HF_DA3_MODEL
if _da3_model == HF_DA3_MODEL:
    print("MODEL_FALLBACK hf", HF_DA3_MODEL, flush=True)
_phase("model")

# --- vinsd: dataset-first, apt+build fallback, harvest after build ---
# Dataset layout (dataset root, mirrored by vinsd-harvest.tar.gz):
#   vinsd                  prebuilt sidecar binary
#   libs/<soname>          ldd-resolved non-system .so files
#   vinsd-manifest.json    schema/kind/bundle_version/arch/glibc/os +
#                          {path,size,sha256} pins for vinsd and each lib
# Base libs (glibc/libstdc++ family) are NOT harvested: they must come
# from the Kaggle image, and the smoke test below fails over to
# apt+build if the image's base ABI no longer matches the binary.
_VINSD_BASE_PREFIXES = ("libc.so", "libstdc++.so", "libm.so",
                        "libmvec.so", "libpthread.so", "libdl.so",
                        "librt.so", "libgcc_s.so", "ld-linux",
                        "linux-vdso")
_VINSD_HARVEST_TAR = "/kaggle/working/vinsd-harvest.tar.gz"

def _is_base_lib(name):
    return os.path.basename(name).startswith(_VINSD_BASE_PREFIXES)

def _parse_ldd(text):
    # -> [(soname, resolved_path_or_None)]; None means "not found".
    entries = []
    for line in text.splitlines():
        line = line.strip()
        m = re.match(r"(\S+)\s+=>\s+(\S+)", line)
        if m:
            entries.append((m.group(1),
                            None if m.group(2) == "not" else m.group(2)))
            continue
        m = re.match(r"(\S+)\s+\(0x[0-9a-fA-F]+\)$", line)
        if m:  # linux-vdso / ld-linux lines have no "=>"
            entries.append((m.group(1), m.group(1)))
    return entries

def _glibc_tuple(text):
    try:
        return tuple(int(p) for p in str(text).split(".") if p.isdigit())
    except Exception:
        return ()

def _os_release():
    info = {}
    try:
        for line in open("/etc/os-release"):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                info[k] = v.strip().strip('"')
    except Exception:
        pass
    return {k: info.get(k, "") for k in
            ("ID", "VERSION_ID", "PRETTY_NAME")}

def _vinsd_scoped_env(libs_dir):
    # LD_LIBRARY_PATH for the vinsd subprocess only, never exported to
    # this kernel: pip / cv2 / torch in this process must not pick up
    # the harvested OpenCV/Ceres libs. The adapter spawns vinsd with
    # env=dict(os.environ) (spatial_memory.VinsdProcess._spawn), so the
    # runtime path is scoped via an `env` wrapper inside VINSD_CMD
    # (shlex.split by the adapter); this dict is for the smoke test.
    env = dict(os.environ)
    old = env.get("LD_LIBRARY_PATH", "")
    env["LD_LIBRARY_PATH"] = libs_dir + ((":" + old) if old else "")
    return env

def _smoke_vinsd(vinsd_path, libs_dir):
    # Raises ValueError(reason) on any failure. ldd must resolve every
    # non-base lib from libs_dir (proves the harvest is complete, not
    # silently borrowing apt-installed system copies), then
    # `vinsd --help` must exit 0 with usage: sidecar/main.cpp handles
    # --help before any config/stream work, and LD_BIND_NOW=1 forces
    # full symbol/version resolution at startup instead of lazy binding.
    env = _vinsd_scoped_env(libs_dir)
    env["LD_BIND_NOW"] = "1"
    r = subprocess.run(["ldd", vinsd_path], env=env,
                       capture_output=True, text=True, timeout=30)
    out = (r.stdout or "") + (r.stderr or "")
    if r.returncode != 0 or "not found" in out:
        raise ValueError("ldd failed: " + out.strip()[-300:])
    libs_real = os.path.realpath(libs_dir)
    for soname, path in _parse_ldd(r.stdout or ""):
        if _is_base_lib(soname):
            continue
        if not path or os.path.realpath(path).rsplit("/", 1)[0] \
                != libs_real:
            raise ValueError(f"ldd {soname} resolved outside libs/: "
                             f"{path}")
    r = subprocess.run([vinsd_path, "--help"], env=env,
                       capture_output=True, text=True, timeout=15)
    if r.returncode != 0 or "usage:" not in (r.stdout + r.stderr):
        raise ValueError(f"--help rc={r.returncode}: "
                         + (r.stdout + r.stderr).strip()[-300:])

def _try_dataset_vinsd():
    # -> (vinsd_path, libs_dir) or None (-> apt+build fallback).
    try:
        if not _ds:
            raise ValueError("no dataset mounted")
        src_vinsd = os.path.join(_ds, "vinsd")
        src_libs = os.path.join(_ds, "libs")
        src_manifest = os.path.join(_ds, "vinsd-manifest.json")
        for p in (src_vinsd, src_manifest):
            if not os.path.isfile(p):
                raise ValueError("missing " + os.path.basename(p))
        if not os.path.isdir(src_libs):
            raise ValueError("missing libs/")
        with open(src_manifest) as f:
            manifest = json.load(f)
        if manifest.get("schema") != 1 or \
                manifest.get("kind") != "vinsd-harvest":
            raise ValueError("manifest schema/kind mismatch")
        # A vinsd built for another bundle version must never run
        # silently against this bundle's adapter/protocol.
        if manifest.get("bundle_version") != EXPECTED_BUNDLE_VERSION:
            raise ValueError("manifest bundle_version "
                             + str(manifest.get("bundle_version")))
        if manifest.get("arch") and \
                manifest["arch"] != platform.machine():
            raise ValueError("manifest arch " + str(manifest["arch"]))
        want_glibc = _glibc_tuple(manifest.get("glibc", ""))
        have_glibc = _glibc_tuple(platform.libc_ver()[1])
        if want_glibc and have_glibc and want_glibc > have_glibc:
            raise ValueError(f"manifest glibc {manifest['glibc']} > "
                             f"image {platform.libc_ver()[1]}")
        def _check(entry, src):
            if not isinstance(entry, dict) or \
                    entry.get("size") != os.path.getsize(src) or \
                    entry.get("sha256") != _sha256_file(src):
                raise ValueError("sha256/size mismatch "
                                 + os.path.basename(src))
        _check(manifest.get("vinsd"), src_vinsd)
        lib_entries = manifest.get("libs")
        if not isinstance(lib_entries, list) or not lib_entries:
            raise ValueError("manifest libs empty")
        seen = set()
        for entry in lib_entries:
            rel = entry.get("path", "") if isinstance(entry, dict) \
                else ""
            name = os.path.basename(rel)
            # Only flat libs/<soname> entries; no traversal, no dupes.
            if rel != "libs/" + name or not name or name in seen:
                raise ValueError("manifest bad lib path " + str(rel))
            seen.add(name)
            src = os.path.join(src_libs, name)
            if not os.path.isfile(src):
                raise ValueError("missing libs/" + name)
            _check(entry, src)
        dest = os.path.join(WORK, "vinsd-dataset")
        if os.path.isdir(dest):
            shutil.rmtree(dest)
        dest_libs = os.path.join(dest, "libs")
        os.makedirs(dest_libs)
        vinsd_path = os.path.join(dest, "vinsd")
        shutil.copy2(src_vinsd, vinsd_path)
        os.chmod(vinsd_path, 0o755)
        for entry in lib_entries:
            name = os.path.basename(entry["path"])
            dst = os.path.join(dest_libs, name)
            shutil.copy2(os.path.join(src_libs, name), dst)
            os.chmod(dst, 0o755)
        _smoke_vinsd(vinsd_path, dest_libs)
        print("VINSD_OK dataset", vinsd_path,
              f"libs={len(lib_entries)}", flush=True)
        return vinsd_path, dest_libs
    except Exception as _e:
        print("VINSD_SKIP dataset", str(_e)[:300], flush=True)
        return None

def _harvest_vinsd(vinsd_path):
    # Package vinsd + non-base ldd libs + manifest for upload into the
    # private dataset. Guarded: any failure prints HARVEST_SKIP and
    # never breaks startup. Contains no Kaggle token/credential.
    tmp_tar = _VINSD_HARVEST_TAR + ".tmp"
    try:
        r = subprocess.run(["ldd", vinsd_path], capture_output=True,
                           text=True, timeout=30)
        if r.returncode != 0 or "not found" in (r.stdout + r.stderr):
            raise ValueError("ldd failed: "
                             + (r.stdout + r.stderr).strip()[-300:])
        libs = {}  # soname -> resolved source path
        for soname, path in _parse_ldd(r.stdout or ""):
            if _is_base_lib(soname) or not path or \
                    not os.path.isfile(path):
                continue
            name = os.path.basename(soname)
            if name in libs and \
                    os.path.realpath(libs[name]) != \
                    os.path.realpath(path):
                raise ValueError("lib name collision " + name)
            libs[name] = path
        if not libs:
            raise ValueError("no non-base libs resolved by ldd")
        stage = os.path.join(WORK, "vinsd-harvest")
        if os.path.isdir(stage):
            shutil.rmtree(stage)
        stage_libs = os.path.join(stage, "libs")
        os.makedirs(stage_libs)
        staged_vinsd = os.path.join(stage, "vinsd")
        shutil.copy2(vinsd_path, staged_vinsd)
        os.chmod(staged_vinsd, 0o755)
        lib_entries = []
        for name in sorted(libs):
            dst = os.path.join(stage_libs, name)
            # copy2 follows symlinks: content lands under the soname
            # the loader asks for, not the versioned real filename.
            shutil.copy2(libs[name], dst)
            os.chmod(dst, 0o755)
            lib_entries.append({
                "path": "libs/" + name, "source": libs[name],
                "size": os.path.getsize(dst),
                "sha256": _sha256_file(dst)})
        manifest = {
            "schema": 1, "kind": "vinsd-harvest", "private": True,
            "license_note": "Private use only: GPLv3 VINS-Mono derived "
                            "binary; keep the dataset private, do not "
                            "publish or redistribute.",
            "bundle_version": EXPECTED_BUNDLE_VERSION,
            "created_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ",
                                         time.gmtime()),
            "arch": platform.machine(),
            "glibc": platform.libc_ver()[1],
            "os": _os_release(),
            "vinsd": {"path": "vinsd",
                      "size": os.path.getsize(staged_vinsd),
                      "sha256": _sha256_file(staged_vinsd)},
            "libs": lib_entries,
            "excluded_base_libs": list(_VINSD_BASE_PREFIXES),
        }
        with open(os.path.join(stage, "vinsd-manifest.json"),
                  "w") as f:
            json.dump(manifest, f, indent=2, sort_keys=True)
            f.write("\n")
        # Prove the staged copy stands alone (non-base libs resolve
        # from stage/libs, --help runs) before offering the tarball.
        _smoke_vinsd(staged_vinsd, stage_libs)
        with tarfile.open(tmp_tar, "w:gz", compresslevel=6) as t:
            t.add(staged_vinsd, arcname="vinsd")
            t.add(stage_libs, arcname="libs")
            t.add(os.path.join(stage, "vinsd-manifest.json"),
                  arcname="vinsd-manifest.json")
        os.replace(tmp_tar, _VINSD_HARVEST_TAR)
        print("HARVEST_READY", _VINSD_HARVEST_TAR,
              f"size={os.path.getsize(_VINSD_HARVEST_TAR)}",
              "sha256=" + _sha256_file(_VINSD_HARVEST_TAR),
              f"libs={len(lib_entries)}", flush=True)
        return True
    except Exception as _e:
        print("HARVEST_SKIP", str(_e)[:300], flush=True)
        try:
            os.remove(tmp_tar)
        except Exception:
            pass
        return False

_vinsd_libs_dir = None
_dataset_vinsd = _try_dataset_vinsd()
_phase("vinsd_dataset")
if _dataset_vinsd:
    vinsd, _vinsd_libs_dir = _dataset_vinsd
    print("APT_SKIP dataset vinsd", flush=True)
    _phase("apt")
    print("VINSD_BUILD_SKIP dataset vinsd", flush=True)
    _phase("vins_build")
else:
    # C++ deps (Kaggle container is root; apt needs no sudo)
    subprocess.check_call("apt-get update -qq && DEBIAN_FRONTEND=noninteractive "
        "apt-get install -y -qq --no-install-recommends build-essential cmake git "
        "libopencv-dev libeigen3-dev libceres-dev libboost-filesystem-dev "
        "libboost-system-dev libboost-program-options-dev libgoogle-glog-dev "
        "libgflags-dev libsuitesparse-dev", shell=True)
    print("APT_OK", flush=True)
    _phase("apt")
    upstream = os.path.join(WORK, "upstream-VINS-Mono")
    if not os.path.isdir(upstream):
        subprocess.check_call(["git", "clone", "-q",
            "https://github.com/HKUST-Aerial-Robotics/VINS-Mono", upstream])
        subprocess.check_call(["git", "-C", upstream, "checkout", "-q", "90dabb5"])
        subprocess.check_call(["git", "-C", upstream, "apply",
            os.path.join(WORK, "vins-mono-ceres22.patch")])
    # sidecar CMake expects ../upstream-VINS-Mono relative to sidecar/
    build = os.path.join(WORK, "sidecar", "build")
    subprocess.check_call(["cmake", "-S", os.path.join(WORK, "sidecar"),
                           "-B", build, "-DCMAKE_BUILD_TYPE=Release"])
    subprocess.check_call(["cmake", "--build", build, "-j2"])
    vinsd = os.path.join(build, "vinsd")
    assert os.access(vinsd, os.X_OK)
    print("VINSD_BUILT", vinsd, flush=True)
    _phase("vins_build")
    _harvest_vinsd(vinsd)
_phase("harvest")

os.environ["DEPTH_BACKEND"] = "da3"
os.environ["DA3_MODEL"] = _da3_model
os.environ["DA3_DEVICES"] = "cuda:0,cuda:1"
os.environ["DA3_PROCESS_RES"] = "504"
os.environ["DA3_COMPILE"] = "0"
os.environ["DEPTHPRO2_ENABLE"] = "0"
os.environ["MEMORY_ENABLE"] = "1"
if _vinsd_libs_dir:
    # Scoped LD_LIBRARY_PATH: the adapter shlex.splits VINSD_CMD and
    # spawns it with env=dict(os.environ), so an `env` wrapper sets the
    # path for vinsd alone; this kernel's pip/python/cv2 never see the
    # harvested libs. Existing LD_LIBRARY_PATH is kept after libs/.
    _old_ld = os.environ.get("LD_LIBRARY_PATH", "")
    _ld = _vinsd_libs_dir + ((":" + _old_ld) if _old_ld else "")
    os.environ["VINSD_CMD"] = (
        (shutil.which("env") or "/usr/bin/env") + " "
        + shlex.quote("LD_LIBRARY_PATH=" + _ld) + " "
        + shlex.quote(vinsd) + " --stream {config}")
else:
    os.environ["VINSD_CMD"] = vinsd + " --stream {config}"
os.environ["OMP_NUM_THREADS"] = "1"

_PIP_PKGS = ["av>=12", "zstandard>=0.22", "Pillow", "numpy",
             "opencv-python-headless", "addict", "plyfile", "pycolmap",
             "trimesh", "evo", "huggingface_hub", "safetensors"]
_CHECK_MODS = ("av", "PIL", "zstandard", "cv2", "depth_anything_3",
               "numpy", "addict", "plyfile", "pycolmap", "trimesh",
               "evo", "huggingface_hub", "safetensors")
def _missing_mods():
    importlib.invalidate_caches()
    missing = []
    for m in _CHECK_MODS:
        try:
            if importlib.util.find_spec(m) is None:
                missing.append(m)
        except (ValueError, ModuleNotFoundError):
            # find_spec raises ValueError when a partially-initialised
            # module has __spec__ = None; treat it as missing.
            missing.append(m)
    return missing

def _import_check():
    # Subprocess so a broken native wheel cannot crash this kernel.
    try:
        r = subprocess.run([sys.executable, "-c",
                            "import av, zstandard, cv2, numpy"],
                           capture_output=True, text=True, timeout=180)
    except Exception as _e:
        print("PIP_SKIP import check error", type(_e).__name__, flush=True)
        return False
    if r.returncode != 0:
        print("PIP_SKIP import check failed",
              (r.stderr or r.stdout).strip()[-500:], flush=True)
        return False
    return True

if _missing_mods():
    _pip_done = False
    _force_reinstall = []
    _wheels = os.path.join(_ds, "wheels") if _ds else ""
    if _wheels and glob.glob(os.path.join(_wheels, "*.whl")):
        try:
            # Offline first: --no-deps is deliberate, torch and the
            # transitive deps come from the Kaggle image.
            subprocess.check_call([sys.executable, "-m", "pip", "install",
                "-q", "--no-index", "--find-links", _wheels, "--no-deps",
                "--ignore-requires-python"] + _PIP_PKGS
                + ["depth-anything-3"])
            _still = _missing_mods()
            if _still:
                print("PIP_SKIP offline still missing", _still, flush=True)
            elif _import_check():
                _pip_done = True
                print("PIP_OK offline wheels", flush=True)
            else:
                # Present but unimportable: plain online pip would see
                # the broken install as satisfied, so force reinstall.
                _force_reinstall = ["--force-reinstall"]
        except Exception as _e:
            print("PIP_SKIP offline failed", type(_e).__name__, flush=True)
    if not _pip_done:
        subprocess.check_call([sys.executable, "-m", "pip", "install", "-q"]
            + _force_reinstall + _PIP_PKGS)
        subprocess.check_call([sys.executable, "-m", "pip", "install", "-q",
            "--ignore-requires-python", "--no-deps"] + _force_reinstall
            + ["depth-anything-3"])
        print("PIP_OK online", flush=True)
else:
    print("PIP_OK already installed", flush=True)
_phase("pip")

mod_dir = os.path.join(WORK, "modules")
if mod_dir not in sys.path:
    sys.path.insert(0, mod_dir)
# Same-session rerun: stop the old phone session/memory thread and
# purge only the spatial-memory modules, so the new 10 Hz code is
# loaded without forcing DA3 modules to reload.
_old_adapter = globals().get("adapter")
if _old_adapter is not None and getattr(_old_adapter, "_session", None) is not None:
    try:
        _old_adapter._session.close()
    except Exception:
        pass
for _mod in ("spatial_memory", "voxel_memory", "pose_transform",
             "jupyter_adapter"):
    sys.modules.pop(_mod, None)
from depth import make_backend
from jupyter_adapter import register_adapter
from pipeline import Pipeline, Stats

pipeline = Pipeline(make_backend(), Stats())
_desc = pipeline.backend.describe()
assert _desc.get("backend") == "da3metric-large-dual", _desc
assert _desc.get("synthetic") is False, _desc
adapter = register_adapter(pipeline, idle_timeout_s=1200)
assert adapter.infer_workers == 2, adapter.infer_workers
assert adapter.snapshot()["codec"] == "h264", adapter.snapshot()
print("ADAPTER_READY", "backend=" + _desc["backend"],
      "synthetic=False", "codec=h264",
      "infer_workers", adapter.infer_workers, "memory", "on",
      "bundle=" + EXPECTED_BUNDLE_VERSION,
      "memory_render_hz=10", "memory_v=4", "pose=on", flush=True)
_phase("adapter")
print(f"STARTUP_T phase=total seconds={time.monotonic() - _T0:.1f}", flush=True)
