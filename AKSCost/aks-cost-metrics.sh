#!/usr/bin/env bash
# Pulls Azure Cost Management data with the server's existing az login and publishes it
# to the Prometheus Pushgateway (job="azure-cost") for the AKS Cost dashboard.
# COST_TYPE=AmortizedCost (default): reservations (e.g. the AKS node reserved instance, about £600/month) are spread over the
# VMs that use them, so each month and resource group carries its real share. ActualCost = cash billed (reservation as a
# separate purchase line, covered VMs near £0). A "basis" section pushes both monthly totals so the dashboard can show the difference.
# Cron: 20 6,12 * * * /home/its/scripts/aks-cost-metrics.sh >> /home/its/aks-health/cost.log 2>&1
set -uo pipefail
SUB="${SUB:-5fe68b07-2c76-43d6-82e7-cf27c270d878}"
API="https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
COST_TYPE="${COST_TYPE:-AmortizedCost}"
# Reserved instance billed OUTSIDE this subscription (cost-check.sh showed no Reservation lines), so the dashboard adds it from here.
RI_DESC="${RI_DESC:-3 x Standard_DC4ds_v3, UK South (AKS nodes)}"
RI_MONTHLY_GBP="${RI_MONTHLY_GBP:-529.41}"; RI_START="${RI_START:-2026-06-24}"; RI_END="${RI_END:-2029-06-24}"
RI_RG="${RI_RG:-production-aks-nodes}"     # where the covered VMs live (for the before/after saving)
FULL="${FULL:-}"                            # slow sections (year view, saving) run on the first run of the day or with FULL=1
PUSHGATEWAY_URL="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}' 2>/dev/null):9091}"
GAP="${GAP:-30}"   # seconds between queries - Azure limits how fast cost queries can be made
TODAY=$(date -u +%F)
FROMLM=$(date -u -d "$(date -u +%Y-%m-01) -1 month" +%F)
FROM30=$(date -u -d "30 days ago" +%F)
YESTERDAY=$(date -u -d "1 day ago" +%F)
THIS_MONTH=$(date -u +%Y-%m)
LAST_MONTH=$(date -u -d "$(date -u +%Y-%m-01) -1 month" +%Y-%m)
FROM12M=$(date -u -d "$(date -u +%Y-%m-01) -11 months" +%F)   # 12 calendar months including this one (Azure allows up to 1 year per query)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# query BODY_JSON -> response JSON. Waits and retries only when Azure says "too many requests".
query() {
  local out attempt
  for attempt in 1 2 3 4; do
    out=$(az rest --method post --url "$API" --body "$1" -o json 2>&1) && { echo "$out"; return 0; }
    if [[ $out == *"Too Many Requests"* || $out == *'"429"'* ]]; then
      echo "$(date -u +%FT%T) throttled by Azure, waiting $((60 * attempt))s (attempt $attempt)" >&2
      sleep $((60 * attempt))
    else
      echo "$(date -u +%FT%T) query failed: ${out:0:250}" >&2; return 1
    fi
  done
  return 1
}
# body TIMEFRAME GRANULARITY "GROUP1[,GROUP2]" [FROM TO [TYPE]]
body() {
  jq -cn --arg tf "$1" --arg g "$2" --arg grp "$3" --arg from "${4:-}" --arg to "${5:-}" --arg type "${6:-$COST_TYPE}" '
    {type:$type, timeframe:$tf,
     dataset:{granularity:$g, aggregation:{totalCost:{name:"Cost",function:"Sum"}},
              grouping:[$grp|split(",")[]|select(.!="")|{type:"Dimension",name:.}]}}
    + (if $tf=="Custom" then {timePeriod:{from:($from+"T00:00:00Z"), to:($to+"T23:59:59Z")}} else {} end)'
}
# rows -> one JSON object per row, keyed by column name
rows() { jq -c '.properties as $p | ($p.columns|map(.name)) as $c | $p.rows[] | [$c, .] | transpose | map({(.[0]): .[1]}) | add'; }
RGX='(.ResourceGroupName // "" | if .=="" then "(none)" else ascii_downcase end | gsub("[\"\\\\\\n]";""))'
fail=0
# Each section is pushed separately, so one throttled query never wipes the others' data.
push_section() {  # push_section NAME FILE
  printf 'azure_cost_last_success_timestamp_seconds %s\n' "$(date +%s)" >> "$2"
  printf 'azure_cost_basis_info{type="%s"} 1\n' "$COST_TYPE" >> "$2"
  if curl -sf --max-time 15 -X PUT --data-binary @"$2" "$PUSHGATEWAY_URL/metrics/job/azure-cost/section/$1" >/dev/null; then
    echo "$(date -u +%FT%T) $1: pushed $(grep -c . "$2") metrics"
  else
    echo "$(date -u +%FT%T) $1: WARNING push to $PUSHGATEWAY_URL failed" >&2; fail=1
  fi
}
curl -s --max-time 10 -X DELETE "$PUSHGATEWAY_URL/metrics/job/azure-cost" >/dev/null   # tidy up the old single group
echo "$(date -u +%FT%T) cost basis: $COST_TYPE"

# 1. Month to date by resource group and service
if r=$(query "$(body MonthToDate None ResourceGroupName,ServiceName)"); then
  echo "$r" | rows | jq -r "\"azure_cost_mtd_by_service_gbp{rg=\\\"\" + $RGX + \"\\\",service=\\\"\" + ((.ServiceName // \"Other\") | gsub(\"[\\\"\\\\\\\\\\\\n]\";\"\")) + \"\\\"} \" + (.Cost|tostring)" > "$TMP/services"
  push_section services "$TMP/services"
else fail=1; fi
sleep "$GAP"

# 2. Daily cost since the start of last month by resource group.
#    Month-to-date, last month and the 30-day average are all worked out from this one query.
if r=$(query "$(body Custom Daily ResourceGroupName "$FROMLM" "$TODAY")"); then
  echo "$r" | rows | jq -r "[$RGX, (.UsageDate|tostring|\"\(.[0:4])-\(.[4:6])-\(.[6:8])\"), .Cost] | @tsv" > "$TMP/daily.tsv"
  awk -F'\t' -v tm="$THIS_MONTH" -v lm="$LAST_MONTH" -v f30="$FROM30" -v t30="$YESTERDAY" '
    { rg[$1]=1; printf "azure_cost_daily_gbp{rg=\"%s\",date=\"%s\"} %s\n", $1, $2, $3
      m=substr($2,1,7); if (m==tm) mtd[$1]+=$3; if (m==lm) last[$1]+=$3
      if ($2>=f30 && $2<=t30) avg[$1]+=$3 }
    END { for (k in rg) {
            printf "azure_cost_mtd_gbp{rg=\"%s\"} %.4f\n", k, mtd[k]+0
            printf "azure_cost_last_month_gbp{rg=\"%s\"} %.4f\n", k, last[k]+0
            printf "azure_cost_avg_daily_30d_gbp{rg=\"%s\"} %.4f\n", k, (avg[k]+0)/30 } }' "$TMP/daily.tsv" > "$TMP/daily"
  push_section daily "$TMP/daily"
else fail=1; fi
sleep "$GAP"

# 3. Top 50 resources month to date
if r=$(query "$(body MonthToDate None ResourceId,ServiceName)"); then
  echo "$r" | rows | jq -s -r 'sort_by(-.Cost) | .[0:50][] |
    (.ResourceId // "" | split("/")) as $p |
    def clean: tostring | gsub("[\"\\\\\n]";"");
    "azure_cost_mtd_by_resource_gbp{rg=\"" + (($p[4] // "(none)") | ascii_downcase | clean) + "\",resource=\"" + ($p[-1] // "" | clean) +
    "\",type=\"" + ($p[-2] // "" | clean) + "\",service=\"" + ((.ServiceName // "Other") | clean) + "\"} " + (.Cost|tostring)' > "$TMP/resources"
  push_section resources "$TMP/resources"
else fail=1; fi
sleep "$GAP"

# 4. Monthly cost for the last 12 months by resource group
if r=$(query "$(body Custom Monthly ResourceGroupName "$FROM12M" "$TODAY")"); then
  echo "$r" | rows | jq -r "\"azure_cost_monthly_gbp{rg=\\\"\" + $RGX + \"\\\",month=\\\"\" + (.BillingMonth[0:7]) + \"\\\"} \" + (.Cost|tostring)" > "$TMP/monthly"
  push_section monthly "$TMP/monthly"
else fail=1; fi
sleep "$GAP"

# 5. Reservation details (from config - billed outside this subscription). One payment per month on the start day.
{
  st=$(date -u -d "$RI_START" +%s); en=$(date -u -d "$RI_END" +%s); now=$(date -u +%s)
  echo "azure_reservation_info{description=\"$RI_DESC\",start=\"$RI_START\",end=\"$RI_END\"} 1"
  echo "azure_reservation_monthly_gbp $RI_MONTHLY_GBP"
  echo "azure_reservation_start_timestamp $st"; echo "azure_reservation_end_timestamp $en"
  m="${RI_START:0:7}-01"; n=0; tot=0
  while [ "$(date -u -d "$m" +%s)" -lt "$en" ] && [ "${m:0:7}" \< "$(date -u -d "$(date -u +%Y-%m-01) +13 months" +%Y-%m)" ]; do
    pay=$(date -u -d "${m:0:7}-${RI_START:8:2}" +%s)
    if [ "$pay" -le "$now" ]; then n=$((n+1)); kind=paid; else kind=due; fi
    echo "azure_reservation_payment_gbp{month=\"${m:0:7}\",year=\"${m:0:4}\",status=\"$kind\"} $RI_MONTHLY_GBP"
    m=$(date -u -d "$m +1 month" +%F)
  done
  echo "azure_reservation_payments_made $n"
  echo "azure_reservation_paid_to_date_gbp $(awk -v n=$n -v r=$RI_MONTHLY_GBP 'BEGIN{printf "%.2f", n*r}')"
  echo "azure_reservation_term_total_gbp $(awk -v r=$RI_MONTHLY_GBP -v s=$st -v e=$en 'BEGIN{printf "%.2f", r*int((e-s)/86400/30.44+0.5)}')"
} > "$TMP/ri"
push_section reservation "$TMP/ri"

# 6. Slow sections - first run of the day (before 09:00) or FULL=1: year view and the reservation saving
if [ -n "$FULL" ] || [ "$(date +%H)" -lt 9 ]; then
  sleep "$GAP"
  YEAR=$(date -u +%Y); LY=$((YEAR-1))
  : > "$TMP/year"
  for y in $LY $YEAR; do
    to=$([ "$y" = "$YEAR" ] && echo "$TODAY" || echo "$y-12-31")
    if r=$(query "$(body Custom Monthly ResourceGroupName,ServiceName "$y-01-01" "$to")"); then
      echo "$r" | rows | jq -r --arg y "$y" "\"azure_cost_year_monthly_gbp{year=\\\"\" + \$y + \"\\\",month=\\\"\" + (.BillingMonth[0:7]) + \"\\\",rg=\\\"\" + $RGX + \"\\\",service=\\\"\" + ((.ServiceName // \"Other\") | gsub(\"[\\\"\\\\\\\\\\n]\";\"\")) + \"\\\"} \" + (.Cost|tostring)" >> "$TMP/year"
    else fail=1; fi
    sleep "$GAP"
  done
  # forecast for the rest of this year = days left x the last 30 days' average (all resource groups)
  avg=$(awk -F'\t' -v f="$FROM30" -v t="$YESTERDAY" '$2>=f && $2<=t {s+=$3} END{printf "%.4f", s/30}' "$TMP/daily.tsv" 2>/dev/null)
  left=$(( ( $(date -u -d "$YEAR-12-31" +%s) - $(date -u -d "$TODAY" +%s) ) / 86400 ))
  echo "azure_cost_year_forecast_rest_gbp{year=\"$YEAR\"} $(awk -v a="${avg:-0}" -v d=$left 'BEGIN{printf "%.2f", a*d}')" >> "$TMP/year"
  echo "azure_cost_year_days_left{year=\"$YEAR\"} $left" >> "$TMP/year"
  # reservation saving: covered VMs' monthly cost in RI_RG - average of the 6 full months before the reservation vs full months after
  if [ -s "$TMP/year" ]; then
    awk -v rg="$RI_RG" -v s="${RI_START:0:7}" -v b6="$(date -u -d "${RI_START:0:7}-01 -6 months" +%Y-%m)" -v r="$RI_MONTHLY_GBP" -v tm="$THIS_MONTH" '
      /^azure_cost_year_monthly_gbp/ && index($0, "rg=\"" rg "\"") && index($0, "service=\"Virtual Machines\"") {
        match($0, /month="[0-9-]+"/); m=substr($0, RSTART+7, 7); v=$NF; vm[m]+=v }
      END { nb=0; na=0
        for (m in vm) { if (m < s && m >= b6) { b+=vm[m]; nb++ } else if (m > s && m < tm) { a+=vm[m]; na++ } }
        if (nb > 0) printf "azure_reservation_baseline_vm_monthly_gbp %.2f\nazure_reservation_baseline_months %d\n", b/nb, nb
        if (na > 0) printf "azure_reservation_after_vm_monthly_gbp %.2f\nazure_reservation_after_months %d\n", a/na, na
        if (nb > 0 && na > 0) printf "azure_reservation_saving_monthly_gbp %.2f\n", b/nb - (a/na + r) }' "$TMP/year" >> "$TMP/year"
    push_section year "$TMP/year"
  fi
fi

# 7. Reservation check: whole-subscription monthly totals on BOTH bases (actual = cash billed, amortized = reservation spread) - slow runs only
: > "$TMP/basis"
if [ -n "$FULL" ] || [ "$(date +%H)" -lt 9 ]; then
for t in ActualCost AmortizedCost; do
  if r=$(query "$(body Custom Monthly "" "$FROM12M" "$TODAY" "$t")"); then
    echo "$r" | rows | jq -r --arg t "$t" '"azure_cost_monthly_basis_gbp{basis=\"" + ($t|sub("Cost$";"")|ascii_downcase) + "\",month=\"" + (.BillingMonth[0:7]) + "\"} " + (.Cost|tostring)' >> "$TMP/basis"
  else fail=1; fi
  sleep "$GAP"
done
fi
[ -s "$TMP/basis" ] && push_section basis "$TMP/basis"

if (( fail )); then echo "$(date -u +%FT%T) WARNING: some sections failed - their previous data was kept" >&2; exit 1; fi
echo "$(date -u +%FT%T) all cost sections updated"
