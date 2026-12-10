#!/usr/bin/env python3
"""IT Operations work plan -> on-prem Pushgateway (job="workplan"). Read-only.

Reads the CSVs the Azure Automation runbook writes after the 7pm Planner refresh (Export-WorkPlanTasks.ps1):
  tasks.csv     id,workstream,task,owner,support,start,due,due_quarter,effort_days,priority,status,health,goal,source
  capacity.csv  person,quarter,planned_days,available_days,utilisation   (optional)
Settings file (~/.config/cabi/workplan.env; in the CronJob: Secret cabi-collector-creds):
  WORKPLAN_TASKS_URL='https://<account>.blob.core.windows.net/workplan/tasks.csv?<read-only SAS>'
  WORKPLAN_CAPACITY_URL='https://<account>.blob.core.windows.net/workplan/capacity.csv?<read-only SAS>'   (optional)
  (a local path works too, for testing)
  ~/scripts/workplan-metrics.py --dry-run      prints the metrics instead of pushing
Runs as CronJob monitoring/workplan-collector hourly. Task names are not collected - only counts by owner, goal, workstream.
"""
import csv, io, os, sys, time, datetime, urllib.request, email.utils, shlex

def load_env(path):
    env = {}
    for line in open(path, encoding="utf-8"):
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = (shlex.split(v)[0] if v.strip() else "")
    return env

def fetch(src):
    """Returns (text, last_modified_epoch)."""
    if not src.startswith("http"):
        return open(src, encoding="utf-8-sig").read(), os.path.getmtime(src)
    with urllib.request.urlopen(urllib.request.Request(src, headers={"x-ms-version": "2021-08-06"}), timeout=60) as r:
        lm = r.headers.get("Last-Modified")
        return r.read().decode("utf-8-sig"), (email.utils.parsedate_to_datetime(lm).timestamp() if lm else time.time())

def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")

def line(name, labels, value):
    return "%s{%s} %s" % (name, ",".join('%s="%s"' % (k, esc(v)) for k, v in labels.items()), value)

def warn(msg):
    print("%s WARNING: %s" % (datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%S"), msg), file=sys.stderr)

ACTIVE = {"Not started", "In progress", "Blocked"}
ATTENTION = {"Overdue", "Blocked", "Late start", "Planner date missed"}

def main():
    dry = "--dry-run" in sys.argv
    env = load_env(os.path.join(os.environ.get("CABI_ENV_DIR", os.path.expanduser("~/.config/cabi")), "workplan.env"))
    out, ok = [], 1
    try:
        text, exported = fetch(env["WORKPLAN_TASKS_URL"])
        rows = [r for r in csv.DictReader(io.StringIO(text)) if (r.get("id") or "").startswith("W")]
        need = {"id", "owner", "status", "health", "goal", "workstream", "due_quarter", "effort_days", "due"}
        missing = need - set(rows[0].keys() if rows else [])
        if missing or len(rows) < 50:
            raise ValueError("tasks.csv looks wrong: %d task rows, missing columns %s" % (len(rows), sorted(missing)))
        today = datetime.date.today().isoformat()
        q_now = "%d Q%d" % (datetime.date.today().year, (datetime.date.today().month - 1) // 3 + 1)
        counts, effort, attention, overdue = {}, {}, {}, {}
        for r in rows:
            st = r["status"] or "Not started"
            key = (r["owner"] or "Unassigned", st, r["goal"] or "No goal", r["workstream"] or "None", r["due_quarter"] or "None")
            counts[key] = counts.get(key, 0) + 1
            ek = (st, r["goal"] or "No goal")
            try:
                effort[ek] = effort.get(ek, 0) + float(r["effort_days"] or 0)
            except ValueError:
                pass
            if r["health"] in ATTENTION:
                ak = (r["owner"] or "Unassigned", r["health"])
                attention[ak] = attention.get(ak, 0) + 1
            if st in ACTIVE and r["due"] and r["due"] < today:
                overdue[r["owner"] or "Unassigned"] = overdue.get(r["owner"] or "Unassigned", 0) + 1
        for (o, s, g, w, q), n in sorted(counts.items()):
            out.append(line("workplan_tasks", {"owner": o, "status": s, "goal": g, "workstream": w, "due_quarter": q}, n))
        for (s, g), d in sorted(effort.items()):
            out.append(line("workplan_effort_days", {"status": s, "goal": g}, round(d, 2)))
        for (o, h), n in sorted(attention.items()):
            out.append(line("workplan_tasks_attention", {"owner": o, "health": h}, n))
        for o, n in sorted(overdue.items()):
            out.append(line("workplan_tasks_overdue", {"owner": o}, n))
        total = len(rows)
        done = sum(1 for r in rows if r["status"] == "Done")
        deferred = sum(1 for r in rows if r["status"] == "Deferred")
        out += ["workplan_tasks_total %d" % total, "workplan_tasks_done_total %d" % done,
                "workplan_progress_ratio %s" % (done / max(1, total - deferred)),
                "workplan_export_timestamp %d" % exported]
        due_q = [r for r in rows if r["due_quarter"] == q_now and r["status"] != "Deferred"]
        if due_q:
            out.append(line("workplan_quarter_progress_ratio", {"quarter": q_now},
                            sum(1 for r in due_q if r["status"] == "Done") / len(due_q)))
        if env.get("WORKPLAN_CAPACITY_URL"):
            try:
                ctext, _ = fetch(env["WORKPLAN_CAPACITY_URL"])
                for c in csv.DictReader(io.StringIO(ctext)):
                    out.append(line("workplan_capacity_utilisation_ratio", {"person": c["person"], "quarter": c["quarter"]}, float(c["utilisation"])))
                    if c["quarter"] == q_now:
                        out.append(line("workplan_capacity_utilisation_current_ratio", {"person": c["person"]}, float(c["utilisation"])))
            except Exception as e:  # capacity is optional - keep the task metrics
                warn("capacity.csv not read: %s" % e)
    except Exception as e:
        warn("work plan not read: %s" % e)
        ok, out = 0, []
    out += ["workplan_up %d" % ok, "workplan_collector_last_run_timestamp %d" % time.time()]
    body = "\n".join(sorted(set(out))) + "\n"
    if dry:
        sys.stdout.write(body)
        return
    pg = os.environ.get("PUSHGATEWAY_URL", "http://pushgateway.monitoring.svc:9091")
    req = urllib.request.Request(pg + "/metrics/job/workplan", data=body.encode(), method="PUT" if ok else "POST")
    try:
        urllib.request.urlopen(req, timeout=30)
    except Exception as e:
        warn("push to Pushgateway failed: %s" % e)

if __name__ == "__main__":
    main()
