#!/usr/bin/env python3
"""
Loads the IT Operations work plan into PostgreSQL for the Grafana "IT Operations work plan" dashboard.

Sources (SharePoint, Systems Engineering site > Documents > Team Planning, read with an app registration
that has Sites.Selected *read* on that site only):
  IT_Operations_Work_Plan_2026-2027.xlsx   Work plan, Trend, Capacity and Compliance tabs (values Excel last saved)
  planner-latest.csv                       written by the 7pm Azure Automation runbook (Pull) - live Planner state

Runs as CronJob monitoring/workplan-loader every 15 minutes. It reloads only when one of the two files has
changed since the last successful load, so the dashboard updates within ~15 minutes of the 7pm pull (and of
anyone saving the workbook) and does nothing the rest of the time.

Safety: everything is parsed and sanity-checked BEFORE the database is touched, and the load is one
transaction - a bad or half-saved workbook leaves yesterday's data in place and the run is marked failed.

Usage
  workplan-loader.py                 normal run (change detection)
  workplan-loader.py --force         load even if nothing changed
  workplan-loader.py --dry-run       read + parse + print counts, change nothing
  workplan-loader.py --file wb.xlsx [--planner planner-latest.csv]   load local files instead of SharePoint
  workplan-loader.py --csv-dir DIR   load the four dashboard CSVs (tasks, trend, capacity, compliance)

Environment (from Secret monitoring/workplan-creds, file workplan.env):
  MS_TENANT_ID, MS_CLIENT_ID, MS_CLIENT_SECRET   app registration (client credentials)
  SP_SITE_URL      https://cabi852.sharepoint.com/sites/SystemsEngineering
  SP_LIBRARY       Documents          SP_FOLDER  Team Planning
  WORKBOOK_NAME    IT_Operations_Work_Plan_2026-2027.xlsx
  PLANNER_FILE     planner-latest.csv
  PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD   workplan_loader login
  PUSHGATEWAY_URL  optional - pushes workplan_refresh_* metrics for alerting
  MIN_TASKS        refuse to load fewer tasks than this (default 20)
"""
import argparse, csv, datetime as dt, io, json, os, re, sys, tempfile, urllib.parse, urllib.request
from pathlib import Path

ACTIVE = ('Not started', 'In progress', 'Blocked')
W_ID = re.compile(r'^W\d{3,4}$')


def log(msg):
    print(f"{dt.datetime.now(dt.timezone.utc):%Y-%m-%dT%H:%M:%SZ} {msg}", flush=True)


def env(name, default=None, required=True):
    v = os.environ.get(name, default)
    if required and not v:
        sys.exit(f"Missing environment variable {name} (check workplan.env / the workplan-creds Secret)")
    return v


# ------------------------------------------------------------------ Microsoft Graph (read-only)
class Graph:
    def __init__(self):
        body = urllib.parse.urlencode({
            'grant_type': 'client_credentials', 'client_id': env('MS_CLIENT_ID'),
            'client_secret': env('MS_CLIENT_SECRET'), 'scope': 'https://graph.microsoft.com/.default'}).encode()
        url = f"https://login.microsoftonline.com/{env('MS_TENANT_ID')}/oauth2/v2.0/token"
        self.token = self._json(urllib.request.Request(url, data=body))['access_token']

    @staticmethod
    def _json(req):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            detail = e.read().decode(errors='replace')[:300]
            raise RuntimeError(f"HTTP {e.code} from {req.full_url.split('?')[0]}: {detail}") from None

    def get(self, path):
        req = urllib.request.Request(f"https://graph.microsoft.com/v1.0/{path}",
                                     headers={'Authorization': f'Bearer {self.token}', 'Accept': 'application/json'})
        return self._json(req)

    def folder_items(self):
        site = urllib.parse.urlparse(env('SP_SITE_URL'))
        site_path = site.path.split('/SitePages/')[0].rstrip('/')
        s = self.get(f"sites/{site.netloc}:{site_path}")
        lib = env('SP_LIBRARY', 'Documents')
        drive = next((d for d in self.get(f"sites/{s['id']}/drives")['value'] if d['name'] == lib), None)
        if not drive:
            raise RuntimeError(f"No document library '{lib}' on {env('SP_SITE_URL')}")
        folder = urllib.parse.quote(env('SP_FOLDER', 'Team Planning'))
        return drive['id'], folder

    def item(self, drive, folder, name, required=True):
        try:
            return self.get(f"drives/{drive}/root:/{folder}/{urllib.parse.quote(name)}")
        except RuntimeError as e:
            if not required and 'HTTP 404' in str(e):
                return None
            raise

    @staticmethod
    def download(item, dest):
        url = item.get('@microsoft.graph.downloadUrl')   # short-lived pre-authenticated URL - no token sent
        if not url:
            raise RuntimeError(f"No download URL for {item.get('name')}")
        with urllib.request.urlopen(url, timeout=120) as r, open(dest, 'wb') as f:
            f.write(r.read())


# ------------------------------------------------------------------ parsing
def as_date(v):
    if v is None or v == '':
        return None
    if isinstance(v, dt.datetime):
        return v.date()
    if isinstance(v, dt.date):
        return v
    if isinstance(v, (int, float)) and 20000 < v < 80000:            # Excel serial date
        return (dt.datetime(1899, 12, 30) + dt.timedelta(days=float(v))).date()
    s = str(v).strip()
    for fmt in ('%Y-%m-%d', '%d/%m/%Y', '%Y-%m-%d %H:%M:%S', '%Y-%m'):
        try:
            return dt.datetime.strptime(s[:19], fmt).date()
        except ValueError:
            pass
    return None


def as_num(v):
    if v is None or v == '':
        return None
    try:
        return float(str(v).replace(',', '').replace('%', ''))
    except ValueError:
        return None


def text(v):
    return '' if v is None else str(v).strip()


def parse_workbook(path):
    """Same layout as workplan-dashboard-export.py (the script that built the original dashboard CSVs)."""
    import openpyxl
    wb = openpyxl.load_workbook(path, data_only=True, read_only=True)
    missing = [t for t in ('Work plan', 'Trend', 'Capacity', 'Compliance') if t not in wb.sheetnames]
    if missing:
        raise RuntimeError(f"Workbook is missing tab(s): {', '.join(missing)}")
    out = {}

    # Work plan: headers on row 4, data from row 5. A=ID B=Workstream C=Task D=Source E=Owner F=Support
    # G=Start H=Due I=Due quarter J=Effort K=Priority L=Status ... R=Health S=Team goal ("Goal N: ...")
    tasks = []
    for r in wb['Work plan'].iter_rows(min_row=5, values_only=True):
        if not r or not W_ID.match(text(r[0])):
            continue
        r = list(r) + [None] * (19 - len(r))
        tasks.append(dict(id=text(r[0]), workstream=text(r[1]), task=text(r[2]), source=text(r[3]), owner=text(r[4]),
                          support=text(r[5]), start_date=as_date(r[6]), due_date=as_date(r[7]), due_quarter=text(r[8]),
                          effort_days=as_num(r[9]), priority=text(r[10]), status=text(r[11]), health=text(r[17]),
                          goal=text(r[18]).split(':')[0].strip()))
    out['tasks'] = tasks

    # Trend: B=month (date) C=opened D=closed F=open at month end, from row 5
    trend = []
    for r in wb['Trend'].iter_rows(min_row=5, values_only=True):
        if r and len(r) > 5 and isinstance(r[1], (dt.datetime, dt.date)):
            trend.append(dict(month=as_date(r[1]).replace(day=1), opened=as_num(r[2]), closed=as_num(r[3]),
                              open_at_month_end=as_num(r[5])))
    out['trend'] = trend

    # Capacity: the "By quarter" block - header row of "<quarter> planned" / available pairs, one row per person
    rows = list(wb['Capacity'].iter_rows(values_only=True))
    cap = []
    start = next((k for k, r in enumerate(rows) if r and r[0] and str(r[0]).startswith('By quarter')), None)
    if start is not None:
        hdr = rows[start + 1]
        for r in rows[start + 2:]:
            if not r or not r[0] or r[0] == 'Total' or not isinstance(r[1], (int, float)):
                break
            for c in range(1, len(hdr) - 1):
                h = hdr[c]
                if h and str(h).endswith('planned'):
                    p, a = as_num(r[c]), as_num(r[c + 1])
                    if a:
                        cap.append(dict(person=text(r[0]), quarter=str(h).replace(' planned', '').strip(),
                                        planned_days=round(p or 0, 1), available_days=round(a, 1),
                                        utilisation=round((p or 0) / a, 3)))
    out['capacity'] = cap

    # Compliance: A=date B=obligation C=type D=owner H=linked task I=status, from row 5
    comp = []
    for r in wb['Compliance'].iter_rows(min_row=5, values_only=True):
        if not r or len(r) < 2 or not r[1]:
            continue
        r = list(r) + [None] * (9 - len(r))
        m = re.match(r'(W\d{3,4})', text(r[7]))
        comp.append(dict(date=as_date(r[0]), obligation=text(r[1]), type=text(r[2]), owner=text(r[3]),
                         linked_task=m.group(1) if m else '', status=text(r[8])))
    out['compliance'] = comp
    wb.close()
    return out


def parse_planner(path):
    rows = []
    with open(path, encoding='utf-8-sig', newline='') as f:
        for r in csv.DictReader(f):
            m = re.search(r'\bW\d{3,4}\b', r.get('Task Name', ''))
            rows.append(dict(task_id=r.get('Task ID', ''), w_id=m.group(0) if m else None, title=r.get('Task Name', ''),
                             bucket=r.get('Bucket', ''), status=r.get('Status', ''), priority=r.get('Priority', ''),
                             assigned_to=r.get('Assigned To', ''), start_date=as_date(r.get('Start date')),
                             due_date=as_date(r.get('Due date')), completed_date=as_date(r.get('Completed Date')),
                             labels=r.get('Labels', ''), created_date=as_date(r.get('Created date'))))
    return rows


def parse_csv_dir(d):
    d = Path(d)
    def rd(n):
        with open(d / f'{n}.csv', encoding='utf-8-sig', newline='') as f:
            return list(csv.DictReader(f))
    out = {'tasks': [], 'trend': [], 'capacity': [], 'compliance': []}
    for r in rd('tasks'):
        out['tasks'].append(dict(id=r['id'], workstream=r['workstream'], task=r['task'], source=r['source'], owner=r['owner'],
                                 support=r['support'], start_date=as_date(r['start']), due_date=as_date(r['due']),
                                 due_quarter=r['due_quarter'], effort_days=as_num(r['effort_days']), priority=r['priority'],
                                 status=r['status'], health=r['health'], goal=r['goal']))
    for r in rd('trend'):
        out['trend'].append(dict(month=as_date(r['month'] + '-01'), opened=as_num(r['opened']), closed=as_num(r['closed']),
                                 open_at_month_end=as_num(r['open_at_month_end'])))
    for r in rd('capacity'):
        out['capacity'].append(dict(person=r['person'], quarter=r['quarter'], planned_days=as_num(r['planned_days']),
                                    available_days=as_num(r['available_days']), utilisation=as_num(r['utilisation'])))
    for r in rd('compliance'):
        out['compliance'].append(dict(date=as_date(r['date']), obligation=r['obligation'], type=r['type'], owner=r['owner'],
                                      linked_task=r['linked_task'], status=r['status']))
    return out


def sanity_check(data, min_tasks):
    t = data['tasks']
    problems = []
    if len(t) < min_tasks:
        problems.append(f"only {len(t)} tasks found (expected at least {min_tasks}) - has the Work plan layout changed?")
    ids = [x['id'] for x in t]
    dupes = sorted({i for i in ids if ids.count(i) > 1})
    if dupes:
        problems.append(f"duplicate task IDs: {', '.join(dupes[:10])}")
    if t and sum(1 for x in t if not x['status']) > len(t) / 2:
        problems.append("most tasks have no Status - wrong column?")
    if t and sum(1 for x in t if not x['health']) > len(t) / 2:
        problems.append("most tasks have no Health - workbook saved without recalculating, or column moved?")
    if problems:
        raise RuntimeError('Work plan failed sanity checks, nothing loaded: ' + '; '.join(problems))


# ------------------------------------------------------------------ database
SCHEMA_SQL = Path(__file__).with_name('workplan-schema.sql')


def load(conn, data, planner, meta):
    cols = {
        'tasks': ['id', 'workstream', 'task', 'owner', 'support', 'start_date', 'due_date', 'due_quarter', 'effort_days',
                  'priority', 'status', 'health', 'goal', 'source'],
        'trend': ['month', 'opened', 'closed', 'open_at_month_end'],
        'capacity': ['person', 'quarter', 'planned_days', 'available_days', 'utilisation'],
        'compliance': ['date', 'obligation', 'type', 'owner', 'linked_task', 'status'],
        'planner_tasks': ['task_id', 'w_id', 'title', 'bucket', 'status', 'priority', 'assigned_to', 'start_date', 'due_date',
                          'completed_date', 'labels', 'created_date'],
    }
    with conn.transaction(), conn.cursor() as cur:
        for table, rows in list(data.items()) + ([('planner_tasks', planner)] if planner is not None else []):
            cur.execute(f'TRUNCATE workplan.{table}')
            c = cols[table]
            if rows:
                cur.executemany(f"INSERT INTO workplan.{table} ({', '.join(c)}) VALUES ({', '.join(['%s'] * len(c))})",
                                [tuple(r[k] for k in c) for r in rows])
        # one snapshot per day (last load of the day wins) - gives the history panels
        cur.execute("DELETE FROM workplan.task_snapshots WHERE snapshot_date = current_date")
        cur.execute("""INSERT INTO workplan.task_snapshots (snapshot_date, id, workstream, owner, status, health, due_date, goal)
                       SELECT current_date, id, workstream, owner, status, health, due_date, goal FROM workplan.tasks""")
        cur.execute("""INSERT INTO workplan.refresh_log (status, source, workbook_modified, workbook_etag, planner_modified,
                         planner_etag, tasks, trend, capacity, compliance, planner, note)
                       VALUES ('ok', %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                    (meta['source'], meta.get('wb_modified'), meta.get('wb_etag'), meta.get('pl_modified'), meta.get('pl_etag'),
                     len(data['tasks']), len(data['trend']), len(data['capacity']), len(data['compliance']),
                     None if planner is None else len(planner), meta.get('note')))


def log_failure(note, meta):
    try:
        import psycopg
        with psycopg.connect(connect_timeout=15, autocommit=True) as c:
            c.execute("INSERT INTO workplan.refresh_log (status, source, workbook_modified, workbook_etag, note) VALUES ('failed', %s, %s, %s, %s)",
                      (meta.get('source'), meta.get('wb_modified'), meta.get('wb_etag'), note[:2000]))
    except Exception as e:  # database itself may be the problem
        log(f"WARNING: could not record the failure in refresh_log: {e}")


def push_metrics(ok, meta, data=None):
    """Pushgateway job="workplan". Pushed on every run - loaded, unchanged or failed - for the alert rules."""
    url = os.environ.get('PUSHGATEWAY_URL')
    if not url:
        return
    def ts(iso):
        try:
            return int(dt.datetime.fromisoformat(iso.replace('Z', '+00:00')).timestamp())
        except (AttributeError, ValueError, TypeError):
            return None
    now = int(dt.datetime.now(dt.timezone.utc).timestamp())
    lines = [f"workplan_refresh_ok {1 if ok else 0}", f"workplan_refresh_last_run_timestamp_seconds {now}"]
    for name, key in (('workplan_workbook_saved_timestamp_seconds', 'wb_modified'), ('workplan_planner_pull_timestamp_seconds', 'pl_modified')):
        if ts(meta.get(key)):
            lines.append(f"{name} {ts(meta.get(key))}")
    if ok and data:
        lines.append(f"workplan_refresh_last_load_timestamp_seconds {now}")
        t = data['tasks']
        lines.append(f"workplan_tasks_active {sum(1 for x in t if x['status'] in ACTIVE)}")
        lines.append(f"workplan_tasks_attention {sum(1 for x in t if x['health'] in ('Overdue', 'Blocked', 'Late start', 'Planner date missed'))}")
    try:
        # POST replaces only the metrics named here, so the last-load figures survive "no change" runs
        req = urllib.request.Request(f"{url.rstrip('/')}/metrics/job/workplan", data=('\n'.join(lines) + '\n').encode(), method='POST')
        urllib.request.urlopen(req, timeout=15).close()
    except Exception as e:
        log(f"WARNING: could not push metrics to {url}: {e}")


# ------------------------------------------------------------------ main
def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[1])
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--dry-run', action='store_true')
    ap.add_argument('--file')
    ap.add_argument('--planner')
    ap.add_argument('--csv-dir')
    a = ap.parse_args()
    min_tasks = int(os.environ.get('MIN_TASKS', '20'))
    meta = {}
    tmp = Path(tempfile.mkdtemp(prefix='workplan-'))

    try:
        # 1. locate + (if changed) download
        if a.csv_dir:
            meta['source'] = f"csv:{a.csv_dir}"
            data, planner = parse_csv_dir(a.csv_dir), None
        elif a.file:
            meta['source'] = f"file:{Path(a.file).name}"
            data = parse_workbook(a.file)
            planner = parse_planner(a.planner) if a.planner else None
        else:
            g = Graph()
            drive, folder = g.folder_items()
            wb_name = env('WORKBOOK_NAME', 'IT_Operations_Work_Plan_2026-2027.xlsx')
            wb = g.item(drive, folder, wb_name)
            pl = g.item(drive, folder, env('PLANNER_FILE', 'planner-latest.csv'), required=False)
            meta.update(source='sharepoint', wb_modified=wb['lastModifiedDateTime'], wb_etag=wb['eTag'],
                        pl_modified=pl and pl['lastModifiedDateTime'], pl_etag=pl and pl['eTag'])
            log(f"Workbook saved {wb['lastModifiedDateTime']} by {wb.get('lastModifiedBy', {}).get('user', {}).get('displayName', '?')}"
                + (f"; Planner pull {pl['lastModifiedDateTime']}" if pl else "; no planner-latest.csv"))
            if not (a.force or a.dry_run):
                import psycopg
                with psycopg.connect(connect_timeout=15) as c:
                    last = c.execute("SELECT workbook_etag, planner_etag FROM workplan.refresh_log WHERE status = 'ok' "
                                     "ORDER BY id DESC LIMIT 1").fetchone()
                if last and last[0] == meta['wb_etag'] and last[1] == meta['pl_etag']:
                    log("No change since the last load - nothing to do.")
                    push_metrics(True, meta)
                    return 0
            g.download(wb, tmp / wb_name)
            data = parse_workbook(tmp / wb_name)
            planner = None
            if pl:
                g.download(pl, tmp / 'planner.csv')
                planner = parse_planner(tmp / 'planner.csv')

        # 2. check before touching the database
        sanity_check(data, min_tasks)
        summary = (f"tasks={len(data['tasks'])} trend={len(data['trend'])} capacity={len(data['capacity'])} "
                   f"compliance={len(data['compliance'])} planner={'-' if planner is None else len(planner)}")
        if not data['trend'] or not data['capacity'] or not data['compliance']:
            log(f"WARNING: an empty dataset ({summary}) - check the Trend/Capacity/Compliance tabs")
        if a.dry_run:
            log(f"Dry run, nothing loaded: {summary}")
            for t in data['tasks'][:3]:
                log(f"  sample: {t}")
            return 0

        # 3. load in one transaction
        import psycopg
        with psycopg.connect(connect_timeout=15) as conn:
            conn.execute(SCHEMA_SQL.read_text())     # idempotent: creates/updates tables and views
            conn.commit()
            load(conn, data, planner, meta)
        log(f"Loaded: {summary}")
        push_metrics(True, meta, data)
        return 0
    except Exception as e:
        log(f"FAILED: {e}")
        if not a.dry_run and not a.csv_dir and not a.file:
            log_failure(str(e), meta)
            push_metrics(False, meta)
        return 1


if __name__ == '__main__':
    sys.exit(main())
