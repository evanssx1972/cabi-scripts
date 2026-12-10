#!/usr/bin/env bash
# Read-only sanity check for the AKS Cost dashboard (WIRE Project subscription), using the server's az login.
#  1. Is the reserved instance in this subscription's data?  (cost by ChargeType + PricingModel, actual and amortized, last 12 months)
#  2. Calendar-month totals: whole subscription vs the dashboard's 3 resource groups, actual and amortized - to compare with the portal.
# Takes 3-5 minutes (Azure rate-limits cost queries).   bash cost-check.sh
set -uo pipefail
SUB="${SUB:-5fe68b07-2c76-43d6-82e7-cf27c270d878}"
API="https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
FROM=$(date -u -d "$(date -u +%Y-%m-01) -11 months" +%F); TO=$(date -u +%F); GAP=${GAP:-40}
DASH_RGS='production-aks|production-aks-nodes|production-static'
q() { local out a; for a in 1 2 3 4 5; do out=$(az rest --method post --url "$API" --body "$1" -o json 2>&1) && { echo "$out"; return 0; }
        [[ $out == *"Too Many Requests"* || $out == *'"429"'* ]] || { echo "query failed: ${out:0:200}" >&2; return 1; }
        echo "  (throttled, waiting $((60*a))s)" >&2; sleep $((60*a)); done; return 1; }
body() { jq -cn --arg t "$1" --arg g "$2" --arg grp "$3" --arg f "$FROM" --arg to "$TO" '{type:$t,timeframe:"Custom",timePeriod:{from:($f+"T00:00:00Z"),to:($to+"T23:59:59Z")},
         dataset:{granularity:$g,aggregation:{totalCost:{name:"Cost",function:"Sum"}},grouping:[$grp|split(",")[]|select(.!="")|{type:"Dimension",name:.}]}}'; }
rows() { jq -c '.properties as $p | ($p.columns|map(.name)) as $c | $p.rows[] | [$c, .] | transpose | map({(.[0]): .[1]}) | add'; }
echo "Subscription $SUB, $FROM to $TO"
echo; echo "== 1. Reserved instance in this subscription? (12-month totals by charge type / pricing model)"
for t in ActualCost AmortizedCost; do
  r=$(q "$(body $t None ChargeType,PricingModel)") && echo "$r" | rows | jq -r --arg t "$t" '"  \($t | .[0:9])\t\(.ChargeType)\t\(.PricingModel)\t£\(.Cost*100|round/100)"' | sort
  sleep "$GAP"
done
echo "  (Reservation lines = it IS in this subscription; only OnDemand lines = it is billed elsewhere and the dashboard must add it)"
echo; echo "== 2. Calendar-month totals (compare with Cost analysis set to calendar months, same scope)"
r1=$(q "$(body ActualCost Monthly ResourceGroupName)"); sleep "$GAP"; r2=$(q "$(body AmortizedCost Monthly ResourceGroupName)")
jq -rn --argjson a "$(echo "$r1" | rows | jq -s .)" --argjson b "$(echo "$r2" | rows | jq -s .)" --arg rx "^($DASH_RGS)$" '
  def tot(rs; m; f): [rs[] | select(.BillingMonth[0:7]==m and f) | .Cost] | add // 0 | .*100|round/100;
  ([$a[].BillingMonth[0:7]] | unique) as $ms
  | "  Month    | Whole sub actual | 3 dashboard RGs actual | Whole sub amortized | 3 RGs amortized",
    ($ms[] as $m | "  \($m)  | £\(tot($a; $m; true))\t| £\(tot($a; $m; (.ResourceGroupName|ascii_downcase|test($rx))))\t| £\(tot($b; $m; true))\t| £\(tot($b; $m; (.ResourceGroupName|ascii_downcase|test($rx))))"),
    "  TOTAL    | £\([$a[].Cost]|add*100|round/100)\t| £\([$a[]|select(.ResourceGroupName|ascii_downcase|test($rx))|.Cost]|add*100|round/100)\t| £\([$b[].Cost]|add*100|round/100)\t| £\([$b[]|select(.ResourceGroupName|ascii_downcase|test($rx))|.Cost]|add*100|round/100)",
    "",
    "  Other resource groups (not on the dashboard by default): \([$a[] | select(.ResourceGroupName|ascii_downcase|test($rx)|not) | .ResourceGroupName|ascii_downcase] | unique | join(", "))"'
sleep "$GAP"
echo; echo "== 3. AKS node VMs before and after the reservation (Virtual Machines cost in production-aks-nodes, actual, by month)"
r3=$(q "$(body ActualCost Monthly ResourceGroupName,ServiceName)")
echo "$r3" | rows | jq -rs '
  [ .[] | select((.ResourceGroupName|ascii_downcase) == "production-aks-nodes") ] as $n
  | ([$n[].BillingMonth[0:7]] | unique) as $ms
  | "  Month    | Virtual Machines | All node-RG costs",
    ($ms[] as $m | "  \($m)  | £\([$n[] | select(.BillingMonth[0:7]==$m and .ServiceName=="Virtual Machines") | .Cost] | add // 0 | .*100|round/100)\t| £\([$n[] | select(.BillingMonth[0:7]==$m) | .Cost] | add // 0 | .*100|round/100)")'
echo "  Reservation: 3 x Standard_DC4ds_v3 UK South, £529.41/month from 24 Jun 2026 (billed outside these figures if section 1 shows no Reservation lines)"
