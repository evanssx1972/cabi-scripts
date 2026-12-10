#!/usr/bin/env bash
# AKS network topology + health -> Pushgateway (job="aks-network") for the AKS Network Map.
# Read-only on Azure and AKS. Uses the server's az login and ~/.kube/aks-production.config (same as the other aks-*-metrics.sh).
# Covers: cluster network settings, node pools and the subnets they sit in, VNets / subnets / IP usage, NSGs (incl. rules open to the internet),
# VNet peerings, VPN connections (status + traffic), public IPs, load balancers, private endpoints,
# and inside the cluster: LoadBalancer services, ingresses (hosts -> services), pods and network policies per namespace.
#   ~/scripts/aks-network-metrics.sh --dry-run     print the metrics, push nothing
#   ~/scripts/aks-network-metrics.sh --discover    also print the raw Azure fields it read (troubleshooting)
# Cron (every 10 minutes): */10 * * * * /home/its/scripts/aks-network-metrics.sh >> /home/its/aks-health/aks-network.log 2>&1
set -uo pipefail
MODE=${1:-}
RG=${AKS_RG:-production-aks}; CLUSTER=${AKS_NAME:-aks-production}
K() { kubectl --kubeconfig "${AKS_KUBECONFIG:-$HOME/.kube/aks-production.config}" --request-timeout=40s "$@"; }
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; ERRS=$((ERRS+1)); }
ERRS=0
JQ='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\\\\\") | gsub("\"";"\\\"");
def seg: tostring | split("/") | (last // "");
def rgof: tostring | split("/") | .[4] // "";'
dbg() { [ "$MODE" = "--discover" ] && { echo "== $1" >&2; head -c 1500 "$2" >&2; echo >&2; }; return 0; }

if ! az aks show -g "$RG" -n "$CLUSTER" -o json > "$T/aks.json" 2>"$T/err"; then
  echo "$(date -u +%FT%T) ERROR: az aks show failed: $(head -c 300 "$T/err")" >&2
  echo "aksnet_up 0" > "$T/m"; [ "$MODE" = "--dry-run" ] || curl -sf --max-time 20 -X POST --data-binary @"$T/m" "$PG/metrics/job/aks-network" >/dev/null; exit 1
fi
dbg "aks networkProfile" <(jq '.networkProfile, .apiServerAccessProfile, [.agentPoolProfiles[] | {name, vnetSubnetId, podSubnetId}]' "$T/aks.json")
NODE_RG=$(jq -r '.nodeResourceGroup' "$T/aks.json")

{
# ---------------- cluster + node pools
jq -r "$JQ"'. as $a | .networkProfile as $n |
  "aksnet_cluster_info{cluster=\"\(.name)\",location=\"\(.location)\",k8s_version=\"\(.currentKubernetesVersion // .kubernetesVersion)\",network_plugin=\"\($n.networkPlugin // "")\",plugin_mode=\"\($n.networkPluginMode // "")\",network_policy=\"\($n.networkPolicy // "none")\",dataplane=\"\($n.networkDataplane // "")\",service_cidr=\"\($n.serviceCidr // "")\",pod_cidr=\"\($n.podCidr // ([$n.podCidrs[]?] | join(" ")))\",dns_ip=\"\($n.dnsServiceIp // "")\",outbound=\"\($n.outboundType // "")\",lb_sku=\"\($n.loadBalancerSku // "")\",private_api=\"\(.apiServerAccessProfile.enablePrivateCluster // false)\",api_fqdn=\"\(.privateFqdn // .fqdn // "")\",authorized_ip_ranges=\"\([.apiServerAccessProfile.authorizedIpRanges[]?] | length)\",node_rg=\"\(.nodeResourceGroup)\"} 1",
  "aksnet_cluster_power_running \(if (.powerState.code // "Running") == "Running" then 1 else 0 end)",
  (.agentPoolProfiles[] | "aksnet_nodepool_info{pool=\"\(.name)\",mode=\"\(.mode)\",vm_size=\"\(.vmSize)\",os=\"\(.osType)\",subnet=\"\((.vnetSubnetId // "") | seg)\",vnet=\"\((.vnetSubnetId // "") | split("/") | .[8] // "")\",pod_subnet=\"\((.podSubnetId // "") | seg)\",max_pods=\"\(.maxPods // "")\",version=\"\(.currentOrchestratorVersion // .orchestratorVersion // "")\",autoscale=\"\(.enableAutoScaling // false)\"} 1",
                              "aksnet_nodepool_count{pool=\"\(.name)\"} \(.count // 0)",
                              "aksnet_nodepool_running{pool=\"\(.name)\"} \(if (.powerState.code // "Running") == "Running" and (.provisioningState // "Succeeded") == "Succeeded" then 1 else 0 end)")' "$T/aks.json"

# node readiness per pool (AKS node names are aks-<pool>-<id>-vmss...)
if K get nodes -o json > "$T/nodes.json" 2>/dev/null; then
  jq -r '[.items[] | {pool: (.metadata.labels["kubernetes.azure.com/agentpool"] // (.metadata.name | split("-")[1])),
                       ready: ([.status.conditions[]? | select(.type == "Ready") | .status] | first == "True")}]
         | group_by(.pool)[] | "aksnet_nodepool_ready{pool=\"\(.[0].pool)\"} \([.[] | select(.ready)] | length)",
                               "aksnet_nodepool_nodes{pool=\"\(.[0].pool)\"} \(length)"' "$T/nodes.json"
else warn "cannot list AKS nodes"; fi

# ---------------- VNets used by the cluster (from the node pool subnets; managed VNet in the node RG otherwise)
jq -r '[.agentPoolProfiles[] | .vnetSubnetId, .podSubnetId | select(. != null) | sub("/subnets/.*"; "")] | unique[]' "$T/aks.json" > "$T/vnets"
[ -s "$T/vnets" ] || az network vnet list -g "$NODE_RG" --query '[].id' -o tsv > "$T/vnets" 2>/dev/null
for id in $(cat "$T/vnets"); do az network vnet show --ids "$id" -o json 2>/dev/null; done | jq -s '.' > "$T/vnet.json"
dbg "vnets" "$T/vnet.json"
jq -r "$JQ"'.[] | .name as $v | .resourceGroup as $rg |
  "aksnet_vnet_info{vnet=\"\($v)\",rg=\"\($rg)\",address_space=\"\([.addressSpace.addressPrefixes[]?] | join(" "))\",dns=\"\([.dhcpOptions.dnsServers[]?] | join(" "))\"} 1",
  (.subnets[]? | (.addressPrefix // (.addressPrefixes // [] | first) // "") as $p
     | ($p | split("/") | .[1] // "32" | tonumber) as $bits
     | "aksnet_subnet_info{vnet=\"\($v)\",subnet=\"\(.name)\",prefix=\"\($p)\",nsg=\"\((.networkSecurityGroup.id // "") | seg)\",route_table=\"\((.routeTable.id // "") | seg)\",nat_gateway=\"\((.natGateway.id // "") | seg)\",delegation=\"\([.delegations[]?.serviceName] | join(" "))\",service_endpoints=\"\([.serviceEndpoints[]?.service] | join(" "))\"} 1",
       "aksnet_subnet_ips_total{vnet=\"\($v)\",subnet=\"\(.name)\"} \(if $bits <= 29 then (pow(2; 32 - $bits) - 5) else 0 end)",
       "aksnet_subnet_ips_used{vnet=\"\($v)\",subnet=\"\(.name)\"} \(([.ipConfigurations[]?] | length) + ([.privateEndpoints[]?] | length))",
       "aksnet_subnet_private_endpoints{vnet=\"\($v)\",subnet=\"\(.name)\"} \([.privateEndpoints[]?] | length)"),
  (.virtualNetworkPeerings[]? | "aksnet_peering_info{vnet=\"\($v)\",peering=\"\(.name)\",remote_vnet=\"\((.remoteVirtualNetwork.id // "") | seg)\",remote_rg=\"\((.remoteVirtualNetwork.id // "") | rgof)\",remote_space=\"\([.remoteAddressSpace.addressPrefixes[]?] | join(" "))\",gateway_transit=\"\(.allowGatewayTransit // false)\",use_remote_gw=\"\(.useRemoteGateways // false)\"} 1",
                                "aksnet_peering_connected{vnet=\"\($v)\",peering=\"\(.name)\"} \(if .peeringState == "Connected" then 1 else 0 end)")' "$T/vnet.json"

# ---------------- NSGs (on the subnets + the AKS-managed ones in the node RG)
{ jq -r '.[].subnets[]?.networkSecurityGroup.id // empty' "$T/vnet.json"; az network nsg list -g "$NODE_RG" --query '[].id' -o tsv 2>/dev/null; } | sort -u > "$T/nsgs"
for id in $(cat "$T/nsgs"); do az network nsg show --ids "$id" -o json 2>/dev/null; done | jq -s '.' > "$T/nsg.json"
jq -r "$JQ"'.[] | .name as $n |
  ([.securityRules[]? | select(.direction == "Inbound" and .access == "Allow")
     | select(([.sourceAddressPrefix, (.sourceAddressPrefixes[]?)] | map(select(. != null)) | any(. == "*" or . == "Internet" or . == "0.0.0.0/0")))]) as $open |
  "aksnet_nsg_rules{nsg=\"\($n)\"} \([.securityRules[]?] | length)",
  "aksnet_nsg_internet_inbound_rules{nsg=\"\($n)\"} \($open | length)",
  ($open[] | "aksnet_nsg_internet_rule{nsg=\"\($n)\",rule=\"\(.name | esc)\",ports=\"\([.destinationPortRange, (.destinationPortRanges[]?)] | map(select(. != null)) | join(",") | esc)\",priority=\"\(.priority)\"} 1")' "$T/nsg.json"

# ---------------- public IPs, load balancers (node RG + cluster RG)
for g in "$NODE_RG" "$RG"; do az network public-ip list -g "$g" -o json 2>/dev/null; done | jq -s 'add // []' > "$T/pip.json"
jq -r "$JQ"'.[] | (.ipConfiguration.id // "") as $c |
  "aksnet_public_ip_info{name=\"\(.name)\",ip=\"\(.ipAddress // "")\",attached_type=\"\($c | split("/") | .[7] // "")\",attached_to=\"\($c | split("/") | .[8] // "")\",sku=\"\(.sku.name // "")\"} 1"' "$T/pip.json"
for g in "$NODE_RG" "$RG"; do az network lb list -g "$g" -o json 2>/dev/null; done | jq -s 'add // []' > "$T/lb.json"
jq -r "$JQ"'.[] | "aksnet_lb_info{lb=\"\(.name)\",sku=\"\(.sku.name // "")\",rg=\"\(.resourceGroup)\"} 1",
  "aksnet_lb_frontends{lb=\"\(.name)\"} \([.frontendIPConfigurations[]?] | length)",
  "aksnet_lb_rules{lb=\"\(.name)\"} \([.loadBalancingRules[]?] | length)"' "$T/lb.json"
jq -r "$JQ"'.[] | .name as $lb | .frontendIPConfigurations[]? |
  "aksnet_lb_frontend{lb=\"\($lb)\",frontend=\"\(.name)\",private_ip=\"\(.privateIPAddress // "")\",public_ip=\"\((.publicIPAddress.id // "") | seg)\"} 1"' "$T/lb.json"

# ---------------- VPN / ExpressRoute connections in the subscription (Azure side of the HQ tunnel)
az resource list --resource-type Microsoft.Network/connections --query '[].id' -o tsv 2>/dev/null > "$T/cons"
for id in $(cat "$T/cons"); do az network vpn-connection show --ids "$id" -o json 2>/dev/null; done | jq -s '.' > "$T/con.json"
dbg "vpn connections" "$T/con.json"
jq -r "$JQ"'.[] | "aksnet_vpn_connection_info{connection=\"\(.name)\",gateway=\"\((.virtualNetworkGateway1.id // "") | seg)\",peer=\"\((.localNetworkGateway2.id // .virtualNetworkGateway2.id // .peer.id // "") | seg)\",type=\"\(.connectionType // "")\",protocol=\"\(.connectionProtocol // "")\",rg=\"\(.resourceGroup)\"} 1",
  "aksnet_vpn_connected{connection=\"\(.name)\"} \(if .connectionStatus == "Connected" then 1 else 0 end)",
  "aksnet_vpn_ingress_bytes_total{connection=\"\(.name)\"} \(.ingressBytesTransferred // 0)",
  "aksnet_vpn_egress_bytes_total{connection=\"\(.name)\"} \(.egressBytesTransferred // 0)"' "$T/con.json"

# ---------------- private endpoints in the cluster's VNets
az network private-endpoint list -o json 2>/dev/null > "$T/pe.json" || echo '[]' > "$T/pe.json"
jq -r "$JQ"'[$v[0][] | .id] as $vn | .[] | select(.subnet.id as $s | $vn | any(. as $x | $s | startswith($x + "/"))) |
  (.privateLinkServiceConnections[0] // .manualPrivateLinkServiceConnections[0] // {}) as $c |
  "aksnet_private_endpoint_info{name=\"\(.name)\",vnet=\"\(.subnet.id | split("/") | .[8])\",subnet=\"\(.subnet.id | seg)\",target=\"\(($c.privateLinkServiceId // "") | seg)\",target_type=\"\(($c.privateLinkServiceId // "") | split("/") | .[7] // "")\",group=\"\([$c.groupIds[]?] | join(" "))\"} 1",
  "aksnet_private_endpoint_approved{name=\"\(.name)\"} \(if ($c.privateLinkServiceConnectionState.status // "") == "Approved" then 1 else 0 end)"' --slurpfile v "$T/vnet.json" "$T/pe.json" 2>/dev/null \
  || jq -r "$JQ"'.[] | "aksnet_private_endpoint_info{name=\"\(.name)\",vnet=\"\(.subnet.id | split("/") | .[8])\",subnet=\"\(.subnet.id | seg)\",target=\"\(((.privateLinkServiceConnections[0] // {}).privateLinkServiceId // "") | seg)\",target_type=\"\",group=\"\"} 1"' "$T/pe.json"

# ---------------- inside the cluster
if K get svc -A -o json > "$T/svc.json" 2>/dev/null; then
  jq -r "$JQ"'.items[] | select(.spec.type == "LoadBalancer") |
    "aksnet_k8s_lb_service{namespace=\"\(.metadata.namespace)\",service=\"\(.metadata.name)\",ip=\"\([.status.loadBalancer.ingress[]?.ip] | join(" "))\",internal=\"\(.metadata.annotations["service.beta.kubernetes.io/azure-load-balancer-internal"] // "false")\",ports=\"\([.spec.ports[]? | "\(.port)/\(.protocol)"] | join(","))\"} \(if ([.status.loadBalancer.ingress[]?] | length) > 0 then 1 else 0 end)"' "$T/svc.json"
else warn "cannot list AKS services"; fi
if K get ingress -A -o json > "$T/ing.json" 2>/dev/null; then
  jq -r "$JQ"'.items[] | .metadata as $m | (.spec.ingressClassName // $m.annotations["kubernetes.io/ingress.class"] // "") as $cls |
    ([.spec.tls[]?.hosts[]?]) as $tls |
    (.spec.rules[]? | .host as $h | .http.paths[]? |
      "aksnet_ingress_route{namespace=\"\($m.namespace)\",ingress=\"\($m.name)\",class=\"\($cls)\",host=\"\($h // "*")\",path=\"\(.path // "/" | esc)\",service=\"\(.backend.service.name // .backend.serviceName // "")\",tls=\"\(if ($tls | index($h)) then "yes" else "no" end)\"} 1")' "$T/ing.json"
  jq -r '[.items[] | {ns: .metadata.namespace, hosts: [.spec.rules[]?.host]}] | group_by(.ns)[] |
    "aksnet_namespace_ingress_hosts{namespace=\"\(.[0].ns)\"} \([.[].hosts[]] | unique | length)"' "$T/ing.json"
else warn "cannot list AKS ingresses"; fi
if K get pods -A -o json > "$T/pods.json" 2>/dev/null; then
  jq -r '[.items[] | select(.status.phase != "Succeeded") | {ns: .metadata.namespace,
           ok: (.status.phase == "Running" and ([.status.containerStatuses[]? | .ready] | all))}] | group_by(.ns)[] |
    "aksnet_namespace_pods{namespace=\"\(.[0].ns)\"} \(length)", "aksnet_namespace_pods_not_ready{namespace=\"\(.[0].ns)\"} \([.[] | select(.ok | not)] | length)"' "$T/pods.json"
fi
K get networkpolicy -A -o json 2>/dev/null | jq -r '[.items[] | .metadata.namespace] | group_by(.)[] | "aksnet_namespace_network_policies{namespace=\"\(.[0])\"} \(length)"'

echo "aksnet_up 1"
echo "aksnet_collector_errors $ERRS"
echo "aksnet_collector_last_run_timestamp $(date +%s)"
} > "$T/m.raw" 2>"$T/stderr"
cat "$T/stderr" >&2
grep -v '^$' "$T/m.raw" | LC_ALL=C sort -u | awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' > "$T/m"

if [ "$MODE" = "--dry-run" ] || [ "$MODE" = "--discover" ]; then
  cat "$T/m"; echo "== $(wc -l < "$T/m") series" >&2; exit 0
fi
curl -sf --max-time 30 -X PUT --data-binary @"$T/m" "$PG/metrics/job/aks-network" >/dev/null \
  || { echo "$(date -u +%FT%T) WARNING: push to Pushgateway failed" >&2; exit 1; }
