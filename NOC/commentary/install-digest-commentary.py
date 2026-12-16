#!/usr/bin/env python3
"""Adds the Claude-written engineer's briefing to the morning digests.
  python3 install-digest-commentary.py --key                 store the Anthropic API key (prompted, hidden) in Secret monitoring/claude-api
  python3 install-digest-commentary.py --only noc            install / update for the NOC digest only (noc, soc, alerts - comma list)
  python3 install-digest-commentary.py                       install / update for all three digests
  python3 install-digest-commentary.py --test noc            run the NOC digest now, sent to DIGEST_TO only (set it first)
  python3 install-digest-commentary.py --off [--only noc]    switch the briefing off (COMMENTARY_OFF=1); digests carry on as before
  python3 install-digest-commentary.py --on  [--only noc]    switch it back on
Optional facts.txt next to this script (one fact per line, e.g. "We do not run FortiWeb.") is given to the briefing as known context.
Safe to re-run. Each digest script is patched inside its own ConfigMap; a copy of every patched script is saved in ~/digests/ -
copy it over your working copy (e.g. ~/certs/noc-digest.sh) so a later re-install from your copy keeps the briefing."""
import json, os, subprocess, sys, getpass, time
NS = "monitoring"; HERE = os.path.dirname(os.path.abspath(__file__))
ALL = {"noc-digest": "noc", "soc-digest": "soc", "alert-digest": "alerts"}
ONLY = sys.argv[sys.argv.index("--only") + 1].split(",") if "--only" in sys.argv else list(ALL.values())
JOBS = {j: k for j, k in ALL.items() if k in ONLY}
HOOK = 'CMT=${COMMENTARY_SCRIPT:-/commentary/digest-commentary.sh}; [ -f "$CMT" ] && bash "$CMT" %s "$T/body.html"\n'

def k(*a, inp=None, check=True):
    r = subprocess.run(["kubectl", "-n", NS, *a], input=inp, text=True, capture_output=True)
    if check and r.returncode: sys.exit(f"kubectl {' '.join(a[:3])} failed: {r.stderr.strip()}")
    return r

if "--key" in sys.argv:
    key = getpass.getpass("Anthropic API key (input hidden): ").strip()
    if not key.startswith("sk-ant-"): sys.exit("That doesn't look like an Anthropic API key (sk-ant-...) - nothing saved")
    y = k("create", "secret", "generic", "claude-api", f"--from-literal=ANTHROPIC_API_KEY={key}", "--dry-run=client", "-o", "yaml").stdout
    k("apply", "-f", "-", inp=y); print("Secret monitoring/claude-api saved"); sys.exit()

if "--off" in sys.argv or "--on" in sys.argv:
    v = "1" if "--off" in sys.argv else "0"
    for job in JOBS: k("set", "env", f"cronjob/{job}", f"COMMENTARY_OFF={v}", check=False)
    print("briefing", "off" if v == "1" else "on", "for", ", ".join(JOBS)); sys.exit()

if "--test" in sys.argv:
    job = sys.argv[sys.argv.index("--test") + 1] + "-digest" if len(sys.argv) > sys.argv.index("--test") + 1 else "noc-digest"
    to = os.environ.get("DIGEST_TO") or sys.exit("Set DIGEST_TO=you@cabi.org first so only you get the test")
    name = f"{job}-test-{int(time.time())}"
    cj = json.loads(k("get", "cronjob", job, "-o", "json").stdout)
    spec = cj["spec"]["jobTemplate"]["spec"]; c = spec["template"]["spec"]["containers"][0]
    c.setdefault("env", []).append({"name": "DIGEST_TO", "value": to})
    if job == "alert-digest": c["env"].append({"name": "DIGEST_LISTS", "value": f"infra-digest,infra-email|Infrastructure (test)|{to}"})
    body = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": name, "namespace": NS}, "spec": spec}
    k("apply", "-f", "-", inp=json.dumps(body)); print(f"started job {name} - waiting...")
    k("wait", "--for=condition=complete", f"job/{name}", "--timeout=300s", check=False)
    r = k("logs", f"job/{name}", check=False); print(r.stdout + r.stderr)
    k("delete", "job", name, check=False); sys.exit()

# 1. the commentary script (and optional facts) as its own ConfigMap
src = os.path.join(HERE, "digest-commentary.sh")
if not os.path.exists(src): sys.exit("digest-commentary.sh must be next to this script")
args = ["create", "configmap", "digest-commentary", f"--from-file=digest-commentary.sh={src}"]
if os.path.exists(os.path.join(HERE, "facts.txt")): args.append(f"--from-file=facts.txt={os.path.join(HERE, 'facts.txt')}")
k("apply", "-f", "-", inp=k(*args, "--dry-run=client", "-o", "yaml").stdout); print("ConfigMap digest-commentary updated")
if k("get", "secret", "claude-api", check=False).returncode:
    print("  note: Secret claude-api not found yet - run with --key. Until then the digests go out without the briefing.")

os.makedirs(os.path.expanduser("~/digests"), exist_ok=True)
for job, kind in JOBS.items():
    r = k("get", "cronjob", job, "-o", "json", check=False)
    if r.returncode: print(f"{job}: CronJob not found - skipped"); continue
    cj = json.loads(r.stdout); pod = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]; c = pod["containers"][0]
    cmd = " ".join(c.get("command", []) + c.get("args", []))
    vols = [v for v in pod.get("volumes", []) if "configMap" in v and v["configMap"]["name"] != "digest-commentary"]
    if not vols: print(f"{job}: no script ConfigMap found - skipped"); continue
    cm_name = vols[0]["configMap"]["name"]
    cm = json.loads(k("get", "configmap", cm_name, "-o", "json").stdout)
    keys = [x for x in cm.get("data", {}) if x.endswith(".sh") and x in cmd] or [x for x in cm.get("data", {}) if x.endswith(".sh")]
    if not keys: print(f"{job}: no .sh in ConfigMap {cm_name} - skipped"); continue
    key = keys[0]; s = cm["data"][key]
    open(os.path.expanduser(f"~/digests/{key}.before-commentary-{time.strftime('%Y%m%d-%H%M')}"), "w").write(s)
    # 2. hook in the digest script, just before the dry-run / send step
    if "digest-commentary" not in s:
        if kind == "alerts":
            mark = '  if [ "$MODE" = "--dry-run" ]; then echo "== To: $TO"'
            hook = "  " + HOOK % '"alerts:$NAME"'
        else:
            mark = 'if [ "$MODE" = "--dry-run" ]; then\n'
            hook = HOOK % kind
        if s.count(mark) < 1: print(f"{job}: could not find where to add the briefing in {key} - skipped"); continue
        s = s.replace(mark, hook + mark, 1)
        cm["data"][key] = s
        for f in ("resourceVersion", "uid", "creationTimestamp", "managedFields", "annotations"): cm["metadata"].pop(f, None)
        k("apply", "-f", "-", inp=json.dumps(cm))
        print(f"{job}: briefing added to {key} (ConfigMap {cm_name})")
    else: print(f"{job}: script already has the briefing")
    open(os.path.expanduser(f"~/digests/{key}"), "w").write(s)
    # 3. CronJob: mount the commentary script, pass the key (optional - missing Secret = no briefing, digest still sent)
    changed = False
    if not any(v.get("name") == "commentary" for v in pod.get("volumes", [])):
        pod.setdefault("volumes", []).append({"name": "commentary", "configMap": {"name": "digest-commentary"}}); changed = True
    if not any(m.get("name") == "commentary" for m in c.get("volumeMounts", [])):
        c.setdefault("volumeMounts", []).append({"name": "commentary", "mountPath": "/commentary", "readOnly": True}); changed = True
    if not any(e.get("name") == "ANTHROPIC_API_KEY" for e in c.get("env", [])):
        c.setdefault("env", []).append({"name": "ANTHROPIC_API_KEY", "valueFrom": {"secretKeyRef": {"name": "claude-api", "key": "ANTHROPIC_API_KEY", "optional": True}}}); changed = True
    if not any(e.get("name") == "COMMENTARY_REDACT" for e in c.get("env", [])):
        c["env"].append({"name": "COMMENTARY_REDACT", "value": "emails"}); changed = True
    if changed:
        for f in ("resourceVersion", "uid", "creationTimestamp", "managedFields", "generation"): cj["metadata"].pop(f, None)
        cj.pop("status", None)
        k("apply", "-f", "-", inp=json.dumps(cj)); print(f"{job}: CronJob updated (mount /commentary, key from Secret claude-api)")
    else: print(f"{job}: CronJob already set up")
print(f"\nDone for: {', '.join(JOBS)}. Test with:  DIGEST_TO=you@cabi.org python3 install-digest-commentary.py --test noc")
