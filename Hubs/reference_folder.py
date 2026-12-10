#!/usr/bin/env python3
"""One-off: put the community dashboards (Helm-provisioned) into "7. Reference" and drop the four duplicates.
Why a provider rename: Grafana does not move an already-provisioned dashboard when only the folder name changes.
Renaming the providers (default -> ref-default, ...) makes Grafana remove the old copies and provision fresh ones
into "7. Reference" on the next start. Writes ~/grafana-values-reference.yaml; dry run unless --apply.
  python3 reference_folder.py            show the change
  python3 reference_folder.py --apply    helm upgrade (Grafana restarts, about a minute) + wait"""
import json, subprocess, sys, os, time
run = lambda *a: subprocess.run(a, capture_output=True, text=True, check=True).stdout
v = json.loads(run("helm", "-n", "monitoring", "get", "values", "grafana", "-o", "json"))
json.dump(v, open(os.path.expanduser(f"~/grafana-values-before-reference-{time.strftime('%Y%m%d-%H%M')}.json"), "w"), indent=1)
DROP = {"default": ["kubernetes-cluster", "pod-resources"], "apps": ["longhorn", "rabbitmq-overview"]}
provs = v["dashboardProviders"]["dashboardproviders.yaml"]["providers"]
dash = v.get("dashboards", {})
for p in provs:
    old = p["name"]; new = old if old.startswith("ref-") else f"ref-{old}"
    p.update({"name": new, "folder": "7. Reference", "options": {**p.get("options", {}), "path": f"/var/lib/grafana/dashboards/{new}"}})
    d = dash.pop(old, dash.get(new, {}))
    for k in DROP.get(old, []): d.pop(k, None)
    dash[new] = d
    print(f"  provider {old} -> {new}: folder 7. Reference, dashboards: {', '.join(sorted(d)) or '-'}")
v["dashboards"] = dash
import yaml
out = os.path.expanduser("~/grafana-values-reference.yaml"); yaml.safe_dump(v, open(out, "w"), sort_keys=False)
print(f"  image tag kept: {(v.get('image') or {}).get('tag')}  |  full values written to {out}")
if "--apply" not in sys.argv: print("Dry run - run again with --apply."); sys.exit(0)
chart = json.loads(run("helm", "-n", "monitoring", "list", "-f", "^grafana$", "-o", "json"))[0]["chart"]; ver = chart.rsplit("-", 1)[1]
repo = next(r["name"] for r in json.loads(run("helm", "repo", "list", "-o", "json")) if "grafana" in r["url"])
# full values, no --reuse-values: so the dropped dashboards really go
print(run("helm", "upgrade", "grafana", f"{repo}/grafana", "-n", "monitoring", "--version", ver, "-f", out).splitlines()[0])
print(run("kubectl", "-n", "monitoring", "rollout", "status", "deploy/grafana", "--timeout=300s").strip())
