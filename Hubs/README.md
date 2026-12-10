# CABI Grafana hubs

One tabbed dashboard per audience, all built the same way. Design: "CABI Grafana redesign - hubs with tabs".

| File | What it is |
| --- | --- |
| `cabi_dash.py` | Shared kit: CABI look (restyle), native panels (tile, table, chart, bars, text), hub / tab / section structure |
| `hubs/<name>.py` | One per hub: its tabs and where their panels come from |
| `sources/<uid>.json` | Snapshots of existing dashboards a hub still uses (until each is rewritten with native panels) |
| `publish_hubs.py` | Builds and publishes hubs; dry run by default |
| `build/` | What was last built (for checking; not needed to publish) |

## Use (on kubernetes-master-01, in ~/hubs)

```bash
set -a; source ~/.config/cabi/grafana.env; set +a
python3 publish_hubs.py soc --snapshot   # refresh sources/ from the live dashboards
python3 publish_hubs.py soc              # dry run
python3 publish_hubs.py soc --apply      # publish
git add -A && git commit -m "SOC hub: <what changed>"
```

## Rules

- Never edit a hub in the Grafana UI: the next publish overwrites it. Change the hub file and publish.
- Every tab: section tiles on top (auto grid, up to 8 across), tables and charts full width underneath, maps in a tall row.
- Links to old dashboards are pointed at the hub tab automatically.
- When a source dashboard has been rewritten with native panels in its hub file, its snapshot is deleted from `sources/`.
