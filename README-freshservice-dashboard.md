# Helpdesk tickets dashboard (Freshservice → Grafana)

Grafana dashboard **Helpdesk tickets (Freshservice)**, uid `cabi-freshservice`, for the IT workspace (4).
Read only: nothing is changed in Freshservice.

```
CronJob monitoring/freshservice-collector (every 5 min, 3-59/5)
   freshservice-metrics.sh  -> Freshservice API (read only, ~10-20 calls a run)
   -> Pushgateway job="freshservice", workspace="4"  -> Prometheus  -> Grafana
```

Same pattern as the UptimeRobot / WUG / FortiAnalyzer collectors: key in Secret `cabi-collector-creds`,
script in ConfigMap `cabi-collector-scripts`, both maintained by `install-collectors.sh`.

## Install (kubernetes-master-01)

1. **Key file** - the same Freshservice API key the work plan sync uses (Freshservice > profile picture >
   Profile settings > Your API key):
   ```bash
   cat > ~/.config/cabi/freshservice.env <<'EOF'
   FRESHSERVICE_DOMAIN=cabinternational.freshservice.com
   FRESHSERVICE_API_KEY=paste-the-key-here
   FRESHSERVICE_WORKSPACE_ID=4
   EOF
   chmod 600 ~/.config/cabi/freshservice.env
   ```
2. Copy `freshservice-metrics.sh`, `install-collectors.sh` and `collectors-cronjobs.yaml` (updated versions)
   to the folder you run the collector installer from.
3. **Test the API** (reads only, pushes nothing):
   ```bash
   bash freshservice-metrics.sh --dry-run | head -40
   ```
   The last line shows how many open tickets were read and the API calls used. Check the group names look right.
   - `WARNING: can't list agents (403)` - your Freshservice role can't list agents, so agents show as "Agent 1700...".
     Add names to the env file: `FRESHSERVICE_AGENT_NAMES="17000123456=Ann Smith;17000123457=Bob Jones"`
     (agent IDs are in the agent's profile URL in Freshservice), or use a key from an account that can.
   - `open tickets query failed (400)` - tell Claude; the workspace filter may need changing.
4. **Install**: `./install-collectors.sh` (adds the key to the Secret, the script to the ConfigMap, the CronJob,
   and test-runs every collector including `freshservice-collector`).
5. **Dashboard**: Grafana > Dashboards > New > Import > upload `freshservice-dashboard.json`, data source Prometheus,
   into a folder only IT can view (ticket subjects are shown in the tables).

After changing the script or the key: `./install-collectors.sh --update`.
Logs: `kubectl -n monitoring logs job/<latest freshservice-collector job>`; run now:
`kubectl -n monitoring create job fs-test --from=cronjob/freshservice-collector`.

## Dashboard

| Row | Panels |
|---|---|
| Right now | Open, Unassigned, Past due, First response overdue, Due in 4 hours, Oldest open, Created today, Resolved today |
| Queue | Open by group, by agent, by priority, by age, by status, by category (top 10) |
| Flow | Open / unassigned / past due over time; created and resolved per day |
| Service levels (7 days) | Created, Resolved, Average first response, Average time to resolve, Resolved within due time, Collector health; resolved by agent; created and resolved by group |
| Tickets needing action | Open tickets by due time (red past due, amber within 4 h); unassigned tickets, oldest first. Ticket numbers link to Freshservice |

The **Group** drop-down filters everything. "Open" is every status except Resolved and Closed (custom statuses included).
Times are calendar time, not business hours. Daily and trend charts build up from the day the collector starts.

## Limits

- The Freshservice filter API returns at most 300 tickets, so with more than 300 open the oldest are left out
  (the collector logs a warning; `freshservice_open_tickets_total` vs `_listed` shows it).
- The key is a personal agent key: it reads with that person's permissions and stops working if their account changes.
  A dedicated read-only reporting agent's key is the long-term option - just replace it in the env file and run `--update`.
- The work plan sync uses the same key's rate limit at 19:00 and on Thursdays; the collector uses ~10-20 calls every 5 minutes.
