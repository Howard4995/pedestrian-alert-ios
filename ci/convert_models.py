#!/usr/bin/env python3
import base64, json, pathlib, subprocess, sys, time
ROOT=pathlib.Path.cwd()
MANIFEST_B64="ewogICAgImZpbGVGb3JtYXRWZXJzaW9uIjogIjEuMC4wIiwKICAgICJpdGVtSW5mb0VudHJpZXMiOiB7CiAgICAgICAgIjE1ZTc0OGRiLTc2OTktNGY0My05NWEzLTBhNDUzOTlhZGMyMCI6IHsKICAgICAgICAgICAgImF1dGhvciI6ICJjb20uYXBwbGUuQ29yZU1MIiwKICAgICAgICAgICAgImRlc2NyaXB0aW9uIjogIkNvcmVNTCBNb2RlbCBXZWlnaHRzIiwKICAgICAgICAgICAgIm5hbWUiOiAid2VpZ2h0cyIsCiAgICAgICAgICAgICJwYXRoIjogImNvbS5hcHBsZS5Db3JlTUwvd2VpZ2h0cyIKICAgICAgICB9LAogICAgICAgICI4ODAzZWI2MC1mZDljLTQ4MzctODc0Yi0zNzIyYTY2NmZkMjMiOiB7CiAgICAgICAgICAgICJhdXRob3IiOiAiY29tLmFwcGxlLkNvcmVNTCIsCiAgICAgICAgICAgICJkZXNjcmlwdGlvbiI6ICJDb3JlTUwgTW9kZWwgU3BlY2lmaWNhdGlvbiIsCiAgICAgICAgICAgICJuYW1lIjogIm1vZGVsLm1sbW9kZWwiLAogICAgICAgICAgICAicGF0aCI6ICJjb20uYXBwbGUuQ29yZU1ML21vZGVsLm1sbW9kZWwiCiAgICAgICAgfQogICAgfSwKICAgICJyb290TW9kZWxJZGVudGlmaWVyIjogIjg4MDNlYjYwLWZkOWMtNDgzNy04NzRiLTM3MjJhNjY2ZmQyMyIKfQo="
def run(cmd, check=True):
    print("+"," ".join(cmd),flush=True)
    r=subprocess.run(cmd,text=True,capture_output=True)
    print(r.stdout[-2000:]); print(r.stderr[-2000:],file=sys.stderr)
    if check and r.returncode!=0: raise SystemExit(f"fail {r.returncode} {cmd}")
    return r
try:
    mp=ROOT/"Models/YOLO26n.mlpackage/Manifest.json"
    mp.parent.mkdir(parents=True,exist_ok=True)
    mp.write_bytes(base64.b64decode(MANIFEST_B64))
    run(["xcodegen","generate"])
    run(["xcodebuild","-project","Pedestrian.xcodeproj","-scheme","Pedestrian","-configuration","Debug","-sdk","iphonesimulator","-destination","generic/platform=iOS Simulator","-derivedDataPath","/tmp/probe-dd","build"])
    app=str(list(pathlib.Path("/tmp/probe-dd/Build/Products").rglob("Pedestrian.app"))[0])
    devices=json.loads(run(["xcrun","simctl","list","devices","available","--json"]).stdout)["devices"]
    udid=name=None
    for runtime,devs in devices.items():
        if "iOS" not in runtime: continue
        for d in devs:
            if d.get("isAvailable") and "iPhone" in d["name"]:
                if udid is None or "iPhone 16" in d["name"] or "iPhone 15" in d["name"]:
                    udid,name=d["udid"],d["name"]
    run(["xcrun","simctl","boot",udid],check=False)
    run(["xcrun","simctl","bootstatus",udid,"-b"])
    summary=[f"device={name} udid={udid}"]
    for mode in ["probe-plain","probe-no-web","probe-no-pill","probe-no-preview","normal"]:
        run(["xcrun","simctl","terminate",udid,"com.howard.pedestrian"],check=False)
        run(["xcrun","simctl","uninstall",udid,"com.howard.pedestrian"],check=False)
        run(["xcrun","simctl","install",udid,app])
        args=["xcrun","simctl","launch",udid,"com.howard.pedestrian"]
        if mode!="normal": args.append(mode)
        r=run(args,check=False)
        time.sleep(6)
        shot=ROOT/f"WebUI/ci-sim-v144-{mode}.png"
        run(["xcrun","simctl","io",udid,"screenshot",str(shot)],check=False)
        log=run(["xcrun","simctl","spawn",udid,"log","show","--last","2m","--predicate",'process == "Pedestrian"',"--style","compact"],check=False)
        full=log.stdout+log.stderr
        probe=[ln for ln in full.splitlines() if "PROBE " in ln]
        diag_text="NO diag"
        try:
            cont=run(["xcrun","simctl","get_app_container",udid,"com.howard.pedestrian","data"],check=False).stdout.strip().splitlines()[-1]
            diag=pathlib.Path(cont)/"Library/Application Support/WebDiagnostics/diagnostics.json"
            if diag.exists(): diag_text=diag.read_text(errors="replace")[:20000]
            rules=list(pathlib.Path(cont).rglob("ContentRuleList-*"))
            diag_text+=f"\ncontentRules={len(rules)}"
        except Exception as e:
            diag_text="diag error "+repr(e)
        (ROOT/f"WebUI/ci-sim-v144-{mode}.txt").write_text(
            f"mode={mode} publishing={full.count('Publishing changes')} tcc={full.count('TCCAccessRequest')} probeLines={len(probe)}\n"
            +"\n".join(probe[:120])+"\n---PROBE TAIL---\n"+"\n".join(probe[-40:])
            +"\n---DIAG---\n"+diag_text+"\n")
        summary.append(f"{mode} shotBytes={shot.stat().st_size if shot.exists() else 0} publishing={full.count('Publishing changes')} tcc={full.count('TCCAccessRequest')} probeLines={len(probe)}")
        run(["xcrun","simctl","terminate",udid,"com.howard.pedestrian"],check=False)
        time.sleep(1)
    (ROOT/"WebUI/ci-sim-v144-summary.txt").write_text("\n".join(summary)+"\n")
    print("\n".join(summary))
finally:
    p=ROOT/"Models/YOLO26n.mlpackage/Manifest.json"
    p.parent.mkdir(parents=True,exist_ok=True)
    p.write_bytes(base64.b64decode(MANIFEST_B64))
