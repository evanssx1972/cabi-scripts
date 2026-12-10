#!/usr/bin/env bash
# Read-only certificate check. Usage: ~/scripts/cert-check.sh [DAYS]   (default 30)
# 1) cert-manager certificates on-prem and on AKS   2) what browsers actually get from each on-prem site
# 3) Kubernetes control-plane certificates (kubeadm)
DAYS=${1:-30}; NOW=$(date +%s)
AKS=~/.kube/aks-production.config
hr() { printf '\n== %s\n' "$1"; }

cm() {  # cm "KUBECTL ARGS" CLUSTER
  kubectl $1 get certificate -A -o json 2>/dev/null | jq -r --argjson now "$NOW" --argjson days "$DAYS" --arg c "$2" '
    .items[] | ((.status.notAfter // "") as $na | (if $na=="" then null else (($na|fromdateiso8601) - $now)/86400|floor end)) as $d
    | ([(.status.conditions // [])[] | select(.type=="Ready") | .status][0] // "?") as $r
    | select($r != "True" or ($d != null and $d <= $days))
    | [$c, (if $d==null then "never" else ($d|tostring) end), (if $r=="True" then "ok" else "NOT READY" end),
       .metadata.namespace + "/" + .metadata.name, .spec.issuerRef.name, ((.spec.dnsNames // []) | join(","))] | @tsv'
}
hr "cert-manager certificates expiring within $DAYS days or not ready (negative = already expired)"
{ printf 'CLUSTER\tDAYS\tSTATE\tCERTIFICATE\tISSUER\tHOSTS\n'
  { cm "" on-prem; [ -f "$AKS" ] && cm "--kubeconfig $AKS" aks; } | sort -t$'\t' -k2,2n
} | column -t -s $'\t'

hr "What browsers get from each on-prem site (expiring within $DAYS days, placeholder or no answer)"
IP=$(kubectl -n ingress-nginx get svc -o json 2>/dev/null | jq -r '[.items[] | select(.spec.type=="LoadBalancer") | .status.loadBalancer.ingress[0].ip // empty][0] // empty')
IP=${IP:-10.10.4.136}
echo "(asking the ingress controller at $IP directly, so DNS/firewall do not matter)"
kubectl get ingress -A -o json | jq -r '.items[].spec.tls[]?.hosts[]?' | sort -u |
  xargs -P 20 -I{} sh -c '
    out=$(echo | timeout 6 openssl s_client -connect '"$IP"':443 -servername {} 2>/dev/null | openssl x509 -noout -enddate -issuer 2>/dev/null)
    end=$(echo "$out" | sed -n "s/^notAfter=//p"); raw=$(echo "$out" | sed -n "s/^issuer=//p")
    case "$raw" in *Fake*) iss="PLACEHOLDER (fake cert)";; *) iss=$(echo "$raw" | sed "s/.*O *= *\([^,]*\).*/\1/");; esac
    if [ -z "$end" ]; then printf "%s\t%s\t%s\n" "-" "{}" "NO ANSWER"; else
      d=$(( ($(date -d "$end" +%s) - '"$NOW"') / 86400 )); printf "%s\t%s\t%s\n" "$d" "{}" "$iss"; fi' |
  awk -F'\t' -v days="$DAYS" '$1=="-" || $1<=days || $3 ~ /PLACEHOLDER/' | sort -t$'\t' -k1,1n |
  (printf 'DAYS\tSITE\tISSUER\n'; cat) | column -t -s $'\t'

hr "Kubernetes control-plane certificates (renew yearly - the cluster stops if these expire)"
if sudo -n true 2>/dev/null; then sudo kubeadm certs check-expiration 2>/dev/null | sed -n '/CERTIFICATE/,$p'
else echo "(needs sudo - run: sudo kubeadm certs check-expiration)"; fi