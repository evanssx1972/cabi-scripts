#!/usr/bin/env bash
# Read-only: monthly cost of Log Analytics / Azure Monitor in the WIRE subscription for the last 12 months, by resource group.
# Uses the server's existing az login. Run: bash la-cost.sh
SUB="${SUB:-5fe68b07-2c76-43d6-82e7-cf27c270d878}"
API="https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
FROM=$(date -u -d "$(date -u +%Y-%m-01) -11 months" +%F); TO=$(date -u +%F)
BODY=$(jq -cn --arg f "$FROM" --arg t "$TO" '{type:"ActualCost",timeframe:"Custom",timePeriod:{from:($f+"T00:00:00Z"),to:($t+"T23:59:59Z")},
  dataset:{granularity:"Monthly",aggregation:{totalCost:{name:"Cost",function:"Sum"}},
  grouping:[{type:"Dimension",name:"ServiceName"},{type:"Dimension",name:"ResourceGroupName"}],
  filter:{dimensions:{name:"ServiceName",operator:"In",values:["Log Analytics","Azure Monitor","Insight and Analytics","Sentinel","Microsoft Defender for Cloud"]}}}}')
for a in 1 2 3 4 5; do
  out=$(az rest --method post --url "$API" --body "$BODY" -o json 2>&1) && break
  [[ $out == *"Too Many Requests"* || $out == *429* ]] || { echo "query failed: ${out:0:300}"; exit 1; }
  echo "(throttled, waiting $((60*a))s)"; sleep $((60*a))
done
echo "Log Analytics and monitoring cost, $FROM to $TO (actual, GBP)"
echo "$out" | jq -r '.properties as $p | ($p.columns|map(.name)) as $c | $p.rows[] | [$c,.] | transpose | map({(.[0]):.[1]}) | add
  | [(.BillingMonth[0:7]), .ServiceName, ((.ResourceGroupName // "") | ascii_downcase), (.Cost*100|round/100)] | @tsv' \
  | sort | awk -F'\t' '{printf "  %s  %-22s %-24s £%9.2f\n",$1,$2,$3,$4; t[$1]+=$4} END{print "\n  Month totals:"; for(m in t) printf "  %s  £%.2f\n",m,t[m] | "sort"}'
