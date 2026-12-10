#!/usr/bin/env bash
# Prints field samples from the files fortigate-discover.sh saved (no API calls). Run in ~/fortigate.
D=./fg-discover; cd "$D" || exit 1
s(){ echo; echo "##### $1"; }
s resource;   jq -c '.results | map_values(.[0] | {current, hist: (.historical|keys? // null)})' monitor_system_resource_usage.json
s ha-peer;    jq -c '.results' monitor_system_ha-peer.json
s ha-checks;  jq -c '.results | map({serial_no, is_manage_primary, keys: (.checksum|keys)})' monitor_system_ha-checksums.json
s interfaces; jq -r '.results | to_entries[] | "\(.key)|\(.value.alias)|\(.value.link)|\(.value.speed)|\(.value.ip)"' monitor_system_interface.json
s if-port1;   jq -c '.results | to_entries[0].value' monitor_system_interface.json
s switches;   jq -c '.results[] | {"switch-id", status, state, os_version, connecting_from, type, is_l3, eos_date, ports: (.ports|length)}' monitor_switch-controller_managed-switch_status.json
s sw-ports;   jq -c '.results[0].ports[0:3][]' monitor_switch-controller_managed-switch_status.json
s sw-portkeys; jq -c '[.results[].ports[] | keys[]] | unique' monitor_switch-controller_managed-switch_status.json
s port-stats; jq -c '.results[0].ports | to_entries[1]' monitor_switch-controller_managed-switch_port-stats.json
s health;     jq -c '.results[0]' monitor_switch-controller_managed-switch_health-status.json | cut -c1-2500
s xcvr-keys;  jq -c '[.results[] | keys[]] | unique' monitor_switch-controller_managed-switch_transceivers.json
s routes;     jq -r '.results | group_by(.type)[] | "\(.[0].type): \(length)"' monitor_router_ipv4.json
s ipsec;      jq -c '.results[] | {name, rgwy, type, p2: [.proxyid[] | {p2name, status, expire}]}' monitor_vpn_ipsec.json
s ipsec-p2;   jq -c '.results[0].proxyid[0]' monitor_vpn_ipsec.json
