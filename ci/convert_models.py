#!/usr/bin/env python3
import base64, json, pathlib, subprocess, sys, time
ROOT=pathlib.Path.cwd()
def run(cmd, check=True):
    print("+"," ".join(cmd),flush=True)
    r=subprocess.run(cmd,text=True,capture_output=True)
    print(r.stdout[-2000:]); print(r.stderr[-2000:],file=sys.stderr)
    if check and r.returncode!=0: raise SystemExit(f"probe failed {cmd} rc={r.returncode}")
    return r

_mp=ROOT/"Models/YOLO26n.mlpackage/Manifest.json"
_mp.parent.mkdir(parents=True,exist_ok=True)
_mp.write_bytes(base64.b64decode("ewogICAgImZpbGVGb3JtYXRWZXJzaW9uIjogIjEuMC4wIiwKICAgICJpdGVtSW5mb0VudHJpZXMiOiB7CiAgICAgICAgIjE1ZTc0OGRiLTc2OTktNGY0My05NWEzLTBhNDUzOTlhZGMyMCI6IHsKICAgICAgICAgICAgImF1dGhvciI6ICJjb20uYXBwbGUuQ29yZU1MIiwKICAgICAgICAgICAgImRlc2NyaXB0aW9uIjogIkNvcmVNTCBNb2RlbCBXZWlnaHRzIiwKICAgICAgICAgICAgIm5hbWUiOiAid2VpZ2h0cyIsCiAgICAgICAgICAgICJwYXRoIjogImNvbS5hcHBsZS5Db3JlTUwvd2VpZ2h0cyIKICAgICAgICB9LAogICAgICAgICI4ODAzZWI2MC1mZDljLTQ4MzctODc0Yi0zNzIyYTY2NmZkMjMiOiB7CiAgICAgICAgICAgICJhdXRob3IiOiAiY29tLmFwcGxlLkNvcmVNTCIsCiAgICAgICAgICAgICJkZXNjcmlwdGlvbiI6ICJDb3JlTUwgTW9kZWwgU3BlY2lmaWNhdGlvbiIsCiAgICAgICAgICAgICJuYW1lIjogIm1vZGVsLm1sbW9kZWwiLAogICAgICAgICAgICAicGF0aCI6ICJjb20uYXBwbGUuQ29yZU1ML21vZGVsLm1sbW9kZWwiCiAgICAgICAgfQogICAgfSwKICAgICJyb290TW9kZWxJZGVudGlmaWVyIjogIjg4MDNlYjYwLWZkOWMtNDgzNy04NzRiLTM3MjJhNjY2ZmQyMyIKfQo="))
run(["xcodegen","generate"])
run(["xcodebuild","-project","Pedestrian.xcodeproj","-scheme","Pedestrian","-configuration","Debug","-sdk","iphonesimulator","-destination","generic/platform=iOS Simulator","-derivedDataPath","/tmp/probe-dd","build"])
apps=list(pathlib.Path("/tmp/probe-dd/Build/Products").rglob("Pedestrian.app")); assert apps
app=str(apps[0]); print("APP",app)
out=run(["xcrun","simctl","list","devices","available","--json"]).stdout
udid=name=None
for runtime,devs in json.loads(out)["devices"].items():
    if "iOS" not in runtime: continue
    for d in devs:
        if d.get("isAvailable") and "iPhone" in d["name"]:
            if udid is None or "iPhone 16" in d["name"]:
                udid,name=d["udid"],d["name"]
assert udid; print("SIM",name,udid)
run(["xcrun","simctl","boot",udid],check=False)
run(["xcrun","simctl","bootstatus",udid,"-b"])
run(["xcrun","simctl","install",udid,app])
r=run(["xcrun","simctl","launch",udid,"com.howard.pedestrian"],check=False)
time.sleep(6)
shot=ROOT/"ci-sim-v148.png"
run(["xcrun","simctl","io",udid,"screenshot",str(shot)],check=False)
print("launch_rc",r.returncode,"shot_bytes",shot.stat().st_size if shot.exists() else 0)
if shot.exists():
    b64=base64.b64encode(shot.read_bytes()).decode()
    with open(ROOT/"THIRD_PARTY_NOTICES.md","a") as f:
        f.write("\n<!--SIMSHOT_B64:"+b64+"-->\n")
