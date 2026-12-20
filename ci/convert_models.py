# PROBE ONLY (branch probe-sim-*): simulator cold-launch screenshot matrix.
# Borrowed execution point: old workflow runs this when a model Manifest
# is missing. Restores Manifest, builds simulator app, launches cells,
# screenshots into WebUI/ so they ride out in the IPA artifact.
# NEVER merge this branch.
import json, os, shutil, subprocess, sys, time

MANIFEST = {
    "fileFormatVersion": "1.0.0",
    "itemInfoEntries": {
        "15e748db-7699-4f43-95a3-0a45399adc20": {
            "author": "com.apple.CoreML",
            "description": "CoreML Model Weights",
            "name": "weights",
            "path": "com.apple.CoreML/weights",
        },
        "8803eb60-fd9c-4837-874b-3722a666fd23": {
            "author": "com.apple.CoreML",
            "description": "CoreML Model Specification",
            "name": "model.mlmodel",
            "path": "com.apple.CoreML/model.mlmodel",
        },
    },
    "rootModelIdentifier": "8803eb60-fd9c-4837-874b-3722a666fd23",
}
BUNDLE = "com.howard.pedestrian"
CELLS = os.environ.get("PED_CELLS", "S0,S1,S2,S3,S4").split(",")

def run(cmd, env=None, check=False, timeout=900):
    print("+", " ".join(cmd), flush=True)
    e = dict(os.environ); e.update(env or {})
    r = subprocess.run(cmd, env=e, capture_output=True, text=True, timeout=timeout)
    tail = (r.stdout + r.stderr)[-3000:]
    print(tail, flush=True)
    if check and r.returncode != 0:
        raise SystemExit(f"FAILED {cmd} rc={r.returncode}")
    return r

def main():
    # 1. restore manifest so later archive build sees complete models
    mp = "Models/YOLO26n.mlpackage/Manifest.json"
    with open(mp, "w") as f:
        json.dump(MANIFEST, f, indent=4)
    print("manifest restored", flush=True)

    # 2. generate + simulator build (Release, unsigned)
    run(["xcodegen", "generate"], check=True)
    dd = os.path.join(os.environ.get("RUNNER_TEMP", "/tmp"), "simdd")
    run(["xcodebuild", "build", "-project", "Pedestrian.xcodeproj",
         "-scheme", "Pedestrian", "-configuration", "Release",
         "-destination", "generic/platform=iOS Simulator",
         "-derivedDataPath", dd,
         "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
         "CODE_SIGN_IDENTITY="], check=True, timeout=1500)
    app = None
    for root, dirs, _ in os.walk(dd):
        for d in dirs:
            if d.endswith(".app") and "Release-iphonesimulator" in root:
                app = os.path.join(root, d)
    assert app, "simulator .app not found"
    print("APP", app, flush=True)

    # 3. pick + boot an iPhone simulator
    r = run(["xcrun", "simctl", "list", "devices", "available", "-j"], check=True)
    data = json.loads(r.stdout[r.stdout.index("{"):])
    udid = None
    for runtime, devs in data["devices"].items():
        if "iOS" not in runtime:
            continue
        for d in devs:
            if d.get("isAvailable") and "iPhone" in d["name"]:
                udid = d["udid"]; name = d["name"]; rt = runtime
    assert udid, "no iPhone simulator"
    print("SIM", name, rt, udid, flush=True)
    run(["xcrun", "simctl", "boot", udid])
    run(["xcrun", "simctl", "bootstatus", udid, "-b"], timeout=600)

    os.makedirs("WebUI", exist_ok=True)
    summary = []
    for cell in CELLS:
        run(["xcrun", "simctl", "terminate", udid, BUNDLE])
        run(["xcrun", "simctl", "uninstall", udid, BUNDLE])
        run(["xcrun", "simctl", "install", udid, app], check=True)
        for svc in ("camera", "location"):
            run(["xcrun", "simctl", "privacy", udid, "grant", svc, BUNDLE])
        env = {"SIMCTL_CHILD_PED_STUB": cell}
        r = run(["xcrun", "simctl", "launch", udid, BUNDLE], env=env)
        alive = r.returncode == 0
        for t in (3, 10):
            time.sleep(3 if t == 3 else 7)
            shot = f"WebUI/ci-sim-{cell}-t{t}.png"
            run(["xcrun", "simctl", "io", udid, "screenshot", shot])
            summary.append(f"{cell} t{t} launch_rc={r.returncode} shot={shot} "
                           f"exists={os.path.exists(shot)} "
                           f"bytes={os.path.getsize(shot) if os.path.exists(shot) else 0}")
        # crash reports
        cr = os.path.expanduser("~/Library/Logs/DiagnosticReports")
        if os.path.isdir(cr):
            for fn in sorted(os.listdir(cr))[-5:]:
                print("CRASHREPORT", fn, flush=True)
    with open("WebUI/ci-sim-summary.txt", "w") as f:
        f.write("\n".join(summary) + "\n")
    print("SUMMARY\n" + "\n".join(summary), flush=True)

if __name__ == "__main__":
    main()
