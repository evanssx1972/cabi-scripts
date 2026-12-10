# Freshservice collector - reference for reuse

Everything needed to reuse the Freshservice ticket collector in another Grafana dashboard without setting it up again.
The collector is **already running**: a new dashboard only needs to query the metrics below in Prometheus.
No API key is stored in this document.

## What is already in place

| Item | Value |
|---|---|
| Freshservice | `https://cabinternational.freshservice.com`, API v2, **IT workspace = 4** |
| API key | Steve Evans's personal agent key (Freshservice > profile > Profile settings > Your API key). Same key as the work plan sync (Azure Automation variable `FreshserviceApiKey`) |
| Key file (source) | `~/.config/cabi/freshservice.env` on **kubernetes-master-01** (user `its`, chmod 600) |
| Key in cluster | Secret `monitoring/cabi-collector-creds`, item `freshservice.env` |
| Script | `freshservice-metrics.sh` (bash + curl + jq), in ConfigMap `monitoring/cabi-collector-scripts`; copies in `~/scripts` on master-01 and `C:\scripts` on Steve's PC |
| Schedule | CronJob `monitoring/freshservice-collector`, `3-59/5 * * * *` (Europe/London), image `alpine:3.20` |
| Output | Pushgateway `http://pushgateway.monitoring.svc:9091`, group `job="freshservice", workspace="4"` (PUT, so closed tickets disappear) |
| Installer | `install-collectors.sh` (full) / `install-collectors.sh --update` (script or key changed); job list in `collectors-cronjobs.yaml` |
| Existing dashboard | **Helpdesk tickets (Freshservice)**, uid `cabi-freshservice`, `/d/cabi-freshservice`, Prometheus data source, IT-only folder |
| Docs | `README-freshservice-dashboard.md` (install + dashboard), this file |

Env file format (key never committed):
```
FRESHSERVICE_DOMAIN=cabinternational.freshservice.com
FRESHSERVICE_API_KEY=<key>
FRESHSERVICE_WORKSPACE_ID=4
# optional if the key can't list agents/groups (403):
# FRESHSERVICE_AGENT_NAMES="17000123456=Ann Smith;17000123457=Bob Jones"
# FRESHSERVICE_GROUP_NAMES="17000379790=Systems"
```

## What it reads (every 5 minutes, read only, ~15-25 API calls)

| Call | Used for |
|---|---|
| `GET /api/v2/groups` | group id -> name |
| `GET /api/v2/agents` | agent id -> name (works with the current key) |
| `GET /api/v2/ticket_form_fields?workspace_id=4` | status names incl. custom; "open" = every status except Resolved/Closed. Currently statuses **2, 3, 6, 7** |
| `GET /api/v2/tickets/filter?query="status:N"&workspace_id=4` | all open tickets, one query per status (filter API max 300 a query; a status over 300 is split by priority) |
| `GET /api/v2/tickets?updated_since=<8 days ago>&include=stats&per_page=100&workspace_id=4` | created / resolved / response times for the last 7 days |

Auth: HTTP basic, `<key>:X`. On HTTP 429 it waits for `Retry-After` (max 60 s) and retries.
Baseline when built (16 Nov 2026): ~290 open tickets, 15 API calls a run.

## Metrics (Prometheus, all with `job="freshservice", workspace="4"`)

Per open ticket (one series per ticket; join on `id`):

| Metric | Labels | Value |
|---|---|---|
| `freshservice_open_ticket` | id, subject (first 90 chars), group, agent ("Unassigned" if none), priority (Low/Medium/High/Urgent), status, type (Incident / Service Request), source, category | 1 |
| `freshservice_open_ticket_created_timestamp` | id | unix seconds |
| `freshservice_open_ticket_due_timestamp` | id | unix seconds (only if the ticket has a due date) |
| `freshservice_open_ticket_overdue` | id | 1 if past resolution due (or escalated), else 0 |
| `freshservice_open_ticket_first_response_overdue` | id | 1 if first response overdue, else 0 |

Aggregates:

| Metric | Labels | Meaning |
|---|---|---|
| `freshservice_open_by_age` | group, bucket (`1 Under 1 day` ... `5 Over 4 weeks`) | open tickets by age |
| `freshservice_tickets_created` | group, period (`today` = since UK midnight, `7d`) | tickets created |
| `freshservice_tickets_resolved` | group, period | tickets resolved |
| `freshservice_resolved_within_due` | group, period=`7d` | resolved by their due time |
| `freshservice_resolution_seconds_sum` / `_count` | group, period=`7d` | created -> resolved (average = sum / count) |
| `freshservice_first_response_seconds_sum` / `_count` | group, period=`7d` | created -> first reply |
| `freshservice_tickets_resolved_by_agent` | group, agent, period=`7d` | resolved per agent |
| `freshservice_agent_resolved` | group, agent, type, period=`7d` | resolved per agent and type |
| `freshservice_agent_resolution_seconds_sum` / `_count` | group, agent, type, period=`7d` | time to resolve per agent and type |
| `freshservice_agent_new_tickets` | group, agent, type, period=`7d` | created in 7 days, currently assigned to the agent |

Health:

| Metric | Meaning |
|---|---|
| `freshservice_up` | 1 last run OK, 0 failed (last good figures are kept) |
| `freshservice_collector_last_run_timestamp` | unix seconds of the last run |
| `freshservice_api_calls` | API calls used by the last run |
| `freshservice_open_tickets_total` / `_listed` | open tickets Freshservice reports / the collector read (differ only if the 300-per-query limit was hit) |

Times are calendar time, not business hours. Groups seen when built: Helpdesk, AF Helpdesk, Systems, IT Security,
DevOps Team, Development Team, Finance Systems, FinSys Team, Business Systems, Data Analytics, Procurement, AI-TAG.

## PromQL patterns (copy into new panels)

```promql
# open tickets in some groups
count(freshservice_open_ticket{group=~"$group"})
# past due / first response overdue
sum(freshservice_open_ticket_overdue * on(id) freshservice_open_ticket{group=~"$group"})
# due in the next 4 hours
count(((freshservice_open_ticket_due_timestamp - time()) > 0 < 14400) * on(id) freshservice_open_ticket{group=~"$group"})
# oldest open, days
max((time() - freshservice_open_ticket_created_timestamp) * on(id) freshservice_open_ticket{group=~"$group"}) / 86400
# breakdowns
count by (agent) (freshservice_open_ticket{group=~"$group", type="Incident"})
count by (agent, priority) (freshservice_open_ticket{group=~"$group"})
# per-agent figure that lives on another metric: carry the agent label across with group_left
sum by (agent) (freshservice_open_ticket_overdue * on(id) group_left(agent) freshservice_open_ticket{group=~"$group"})
# ticket table (instant, format table): hours until due, with ticket details
((freshservice_open_ticket_due_timestamp - time()) / 3600) * on(id) group_left(subject, group, agent, priority, status) freshservice_open_ticket{group=~"$group"}
# 7-day averages (weighted across groups)
sum(freshservice_resolution_seconds_sum{period="7d", group=~"$group"}) / sum(freshservice_resolution_seconds_count{period="7d", group=~"$group"})
# created per day (bars, min interval 1d)
max_over_time(sum(freshservice_tickets_created{period="today", group=~"$group"})[1d:5m])
# collector health: seconds since last good run
time() - max(freshservice_collector_last_run_timestamp * (freshservice_up == 1))
```

Grafana variables used in the existing dashboard:
`group` = `label_values(freshservice_open_ticket, group)` (multi, All = `.*`); `engineer` = `label_values(freshservice_open_ticket{group=~"$group"}, agent)`;
`type` = custom `Incident,Service Request`. Ticket link: `https://cabinternational.freshservice.com/a/tickets/${__value.raw}` on the `id` column.

## Reusing it

- **New dashboard on the same data:** nothing to install. Build panels on the metrics above (or copy panels from
  `freshservice-dashboard.json`), give it its own uid, keep it in an IT-only folder (ticket subjects are personal data).
- **Different workspace or a second Freshservice view:** run the script with another env file (e.g. a second Secret item
  `freshservice-hr.env` with its own `FRESHSERVICE_WORKSPACE_ID`) and a second CronJob; the Pushgateway group is keyed by
  workspace, so the series don't clash (filter with `workspace="<id>"`).
- **New figure needed:** add a line to the jq in `freshservice-metrics.sh`, test with `bash freshservice-metrics.sh --dry-run`
  on master-01, then `./install-collectors.sh --update`. Avoid adding per-ticket labels that change often (cardinality).
- **Alerts:** PrometheusRule with label `release: prom-stack` in `monitoring` (as `uptimerobot-alerts.yaml`), e.g.
  `freshservice_up == 0 for 30m`, or past-due tickets above a threshold.

## Limits and housekeeping

- Personal key: reads with Steve's permissions, stops if his account changes. Swap for a read-only reporting agent's key
  by editing the env file on master-01 and running `./install-collectors.sh --update`.
- Rate limit shared with the work plan sync (nightly 19:00, Thursday 15:30) - stay well under it.
- Filter API: 300 tickets per query; handled by per-status/per-priority queries (up to 1,200 per status).
- Pause: `kubectl -n monitoring patch cronjob freshservice-collector -p '{"spec":{"suspend":true}}'`
- Logs: `kubectl -n monitoring get jobs | grep freshservice`, then `kubectl -n monitoring logs job/<name>`
