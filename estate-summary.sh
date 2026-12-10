#!/usr/bin/env bash
# Prints the laptop estate figures straight from Prometheus (for the estate summary / IT director report).
#   ~/scripts/estate-summary.sh            (paste the output back to Claude)
set -uo pipefail
NS=monitoring
POD=$(kubectl -n $NS get pods -o name | grep -m1 'prometheus-prom-stack-kube-prometheus-prometheus') || { echo "Prometheus pod not found"; exit 1; }
q() {   # q <label> <promql>
  local enc; enc=$(jq -rn --arg s "$2" '$s|@uri')
  kubectl -n $NS exec "${POD#pod/}" -c prometheus -- wget -qO- "http://localhost:9090/api/v1/query?query=$enc" 2>/dev/null \
    | jq -r --arg k "$1" '.data.result[]? | "\($k)\t\(.metric | del(.__name__, .job, .instance) | to_entries | map("\(.key)=\(.value)") | join(","))\t\(.value[1])"'
}
q run          'round((time() - max(laptop_collector_last_run_timestamp)) / 60)'
q sections     'laptop_section_ok'
q devices      'laptop_devices'
q src_active   'laptop_source_laptops_active'
q src_laptops  'laptop_source_laptops'
q src_counted  'laptop_source_counted'
q by_srccount  'laptop_active_by_source_count'
q req_list     'laptop_required_agents_list'
q req          'laptop_required_agent'
q all_ok       'laptop_required_all_ok'
q any_missing  'laptop_required_any_missing'
q any_silent   'laptop_required_any_silent'
q os           'laptop_os_compliance'
q os_rel       'laptop_os_release_support'
q cu           'laptop_cu_count'
q prio         'laptop_helpdesk_laptops_by_priority'
q aligned      'laptop_helpdesk_aligned'
q action       'laptop_helpdesk_action'
q issue        'laptop_issue_devices'
q disagree     'laptop_disagree_devices'
q overdue      'laptop_active_replace_overdue'
q age          'laptop_active_by_age_band'
q age_src      'laptop_active_by_age_source'
q due_year     'laptop_active_replace_due_by_year'
q location     'laptop_active_by_location'
q model        'topk(15, laptop_active_by_model)'
q hd_state     'heimdal_endpoints_by_state{type="Workstation"}'
q hd_active    'heimdal_endpoints_active{type="Workstation"}'
q hd_compliant 'heimdal_endpoints_compliant{type="Workstation"}'
