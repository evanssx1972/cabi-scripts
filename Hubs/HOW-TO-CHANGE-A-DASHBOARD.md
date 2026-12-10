# How to change a CABI Grafana dashboard (hubs, December 2026)

Read this before changing anything in CABI's on-prem Grafana (https://internal-grafana.cabi.org, Grafana 13.3.2, Helm release `grafana`, namespace `monitoring`, run from `kubernetes-master-01` as user `its`).

## 1. How it is built now

CABI no longer has ~70 separate dashboards. There are **6 hubs**, one tabbed dashboard per audience:

| Hub | uid | Folder | Audience |
|---|---|---|---|
| Service Health | cabi-hub-health | 1. Service Health | Management, Senior Management, Platform |
| NOC - infrastructure operations | cabi-hub-noc | 2. NOC | Platform, Security, Senior Management |
| Kubernetes and cloud | cabi-hub-k8s | 3. Kubernetes and cloud | Platform, Security, Senior Management |
| Developers | cabi-hub-dev | 4. Developers | Everyone, including anonymous |
| SOC - security operations | cabi-hub-soc | 5. SOC | Security (edit), Platform, Senior Management |
| Service management | cabi-hub-service | 6. Service management | Platform, Helpdesk, Management, Security, Senior Management |

Other folders: **7. Reference** (community Kubernetes dashboards, provisioned by Helm, read-only), **Archive** (the old dashboards, see below).

**The hubs are generated. Never edit a hub in the Grafana UI**: the next publish overwrites it.

Each hub tab is made from one or more **source dashboards**. These are the old dashboards (e.g. `cabi-windows`, `cabi-failed-logins`), now kept in the **Archive** folder. The hub reads a **snapshot** of each source (`~/hubs/sources/<uid>.json`), restyles it and lays it out in tabs.

```
builder script (build_xxx.py)  ->  source dashboard (Archive folder)  ->  snapshot (~/hubs/sources)  ->  hub (published)
```

## 2. Where things live

| What | Where |
|---|---|
| Hub kit, publisher, hub definitions | `~/hubs` on kubernetes-master-01 (Git repo); copy on the PC in `C:\scripts\Hubs` |
| Which source dashboard feeds which hub tab | `~/hubs/hubs/<hub>.py` (soc, noc, k8s, dev, service, health) |
| Builders of the source dashboards | `C:\scripts\<area>\build_*.py` on the PC (e.g. `C:\scripts\SOC\build_soc.py`, `C:\scripts\FailedLogins\build_failed_logins.py`, `C:\scripts\NOC\build_noc.py`); some also in the Claude project under `dashboards/` and `monitoring/` |
| Importer | `~/scripts/import-dashboard.sh <json> "<folder>"` on the master |
| Grafana API token | `~/.config/cabi/grafana.env` (variable GRAFANA_TOKEN). Never print it or put it in a file |

To find the source of a panel: open the hub, note the tab and section. The section title starts with the source's short name (e.g. "Windows - Performance" = `cabi-windows`). `~/hubs/hubs/<hub>.py` maps names to uids. Then `grep -rl <uid> C:\scripts` finds its builder.

## 3. Making a change (the normal way)

1. **Edit the builder** of the source dashboard (e.g. `build_failed_logins.py`), run it and check the JSON it writes. Copy it to the master.
2. **Re-import the source dashboard into its current folder** (Archive):
   ```bash
   set -a; source ~/.config/cabi/grafana.env; set +a
   F=$(curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" https://internal-grafana.cabi.org/api/dashboards/uid/<uid> | jq -r .meta.folderTitle)
   ~/scripts/import-dashboard.sh <file>.json "$F"
   ```
3. **Refresh the snapshot and republish the hub.** Large hubs must go through a port-forward, because the web address rejects requests over about 1 MB (HTTP 413):
   ```bash
   cd ~/hubs; set -a; source ~/.config/cabi/grafana.env; set +a
   kubectl -n monitoring port-forward svc/grafana 3000:80 >/dev/null 2>&1 & sleep 3
   export GRAFANA_URL=http://127.0.0.1:3000
   python3 publish_hubs.py <hub> --snapshot
   python3 publish_hubs.py <hub>            # dry run: tabs and sections
   python3 publish_hubs.py <hub> --apply
   kill %1
   git add -A && git commit -qm "<what changed>"
   ```
4. Optional check that nothing was lost: `python3 sanity_check.py` (same port-forward). It should report all source queries present.

If a source dashboard has **no builder**, export it (`/api/dashboards/uid/<uid>`), edit the JSON, re-import it to Archive, then do step 3.

## 4. Adding something new

- **A new panel on an existing topic:** add it to that topic's source builder (steps above).
- **A new source dashboard:** build and import it to Archive. Add it to a tab in `~/hubs/hubs/<hub>.py` with `HUB.tab_from("<Tab>", "<uid>", names={"<uid>": "<short name>"})` or as an extra uid on an existing tab. Then snapshot and publish.
- **Native panels** (no source dashboard) can be written directly in a hub file with the kit in `~/hubs/cabi_dash.py`: `tile()`, `table()`, `chart()`, `bars()`, `text()`, then `HUB.tab("<Tab>").section("<Title>", panel, ...)`.

## 5. How the source dashboard becomes the hub layout (design for it)

- **Sections** come from the source's rows, and from short markdown heading blocks (`### Title`, height 3 or less), which become the section titles.
- Within each section: **tiles** (stat, gauge, polystat) go on one row, up to 8 across. **Tables and charts are full width**, one under another, 320 px tall. **Maps** (canvas, flow, geomap) get a tall row of their own (720 px).
- **Styling is applied automatically:** tile name 13 px, value 26 px, background colour; bar gauges 13/16 px; tables with small rows. Don't fight it in the builder.
- **Rows titled "How to read..."** are folded and moved to the end of the tab. Rows that were collapsed stay collapsed.
- **Long section titles** (over 45 characters) are cut at the first " - ", then a trailing "( ... )" is dropped.
- **Links** to any source dashboard (`/d/<uid>...`) are rewritten to the hub tab (`/d/<hub>?dtab=<tab>`), and `viewPanel` ids are renumbered. Keep linking to the source uid in builders.
- **Picker variables:** if two sources in one hub use the same variable name for different things, the later one is renamed `<name>_<source>` (e.g. `$dc_vmware`). This happens automatically.
- **Units, thresholds, descriptions** come from the source. Every panel should have a description: what it shows and what to do when it is red.

## 6. Other rules

- **Permissions** are per folder, set by `~/hubs/hub_permissions.py` (table at the top of the file; `--apply`). Only 4. Developers and 7. Reference are open to anonymous viewers. Don't add Viewer-role grants to other folders.
- **Folders** are tidied by `~/hubs/tidy_folders.py`. Don't create new top-level folders; new source dashboards go to Archive.
- **7. Reference** is provisioned by the Grafana Helm values (providers `ref-default`, `ref-k8s-views`, `ref-apps`). Change it via Helm, not the UI.
- **Alert rules** are Prometheus rules (PrometheusRule objects, `~/scripts/*-alerts.yaml`), not Grafana alerts. Their links point to hub tabs (`/d/cabi-hub-...?dtab=...`). After editing a rule file, run `kubectl replace -f <file>`.
- **Emails** (digests, alert template `~/prom-stack-email.yaml`) link to hub tabs, and use Arial throughout.
- **Always shell out with** `set -a; source ~/.config/cabi/grafana.env; set +a` so Python scripts can see the token.
- **Design document:** "CABI Grafana redesign - hubs with tabs" (Claude doc) has the full map and standards.
