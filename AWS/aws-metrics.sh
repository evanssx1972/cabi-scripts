#!/usr/bin/env bash
# AWS (Dev Team account) -> Pushgateway (job="aws"). Read-only IAM user grafana-readonly (Describe/List only, CABI IPs only).
# EC2 instances (state, type, IPs, tags, running since, CPU), EBS volumes and their snapshots (latest, count),
# Data Lifecycle Manager policies, Recycle Bin rules.   /creds/aws.env: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGIONS
#   aws-metrics.sh --debug   print instead of pushing.   Runs every 15 minutes (CronJob monitoring/aws-collector).
set -uo pipefail
set -a; . "${ENVF:-/creds/aws.env}"; set +a
PG=${PUSHGATEWAY_URL:-http://pushgateway.monitoring.svc:9091}; DEBUG=${1:-}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; M="$T/m"; : > "$M"; OK=1
log() { echo "$(date -u +%FT%T) $*" >&2; }
export AWS_PAGER="" AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=3
ACC=$(aws sts get-caller-identity --query Account --output text 2>"$T/err") || { log "ERROR: AWS login failed: $(head -c 300 "$T/err")"; OK=0; }
JQ='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\""); def tag($k): ([.Tags[]? | select(.Key==$k) | .Value][0] // "");
    def ts: if . == null or . == "" then 0 else (sub("\\.[0-9]+";"") | sub("\\+00:00$";"Z") | strptime("%Y-%m-%dT%H:%M:%SZ") | mktime) end;'
sec() { echo "aws_section_ok{region=\"$1\",section=\"$2\"} $3" >> "$M"; }
if [ "$OK" = 1 ]; then
for R in ${AWS_REGIONS//,/ }; do
  A=(--region "$R" --output json)
  if aws ec2 describe-instances "${A[@]}" > "$T/i.json" 2>"$T/err"; then
    jq -r --arg r "$R" --arg acc "$ACC" "$JQ"'.Reservations[].Instances[] | (tag("Name")) as $n |
      "aws_ec2_instance_info{account=\"\($acc)\",region=\"\($r)\",instance_id=\"\(.InstanceId)\",name=\"\($n|esc)\",type=\"\(.InstanceType)\",state=\"\(.State.Name)\",az=\"\(.Placement.AvailabilityZone)\",public_ip=\"\(.PublicIpAddress // "")\",private_ip=\"\(.PrivateIpAddress // "")\",platform=\"\(.PlatformDetails // "" | esc)\",owner=\"\(tag("Owner")|esc)\",project=\"\(tag("Project")|esc)\",cost_code=\"\(tag("CostCode")|esc)\"} 1",
      "aws_ec2_instance_running{region=\"\($r)\",instance_id=\"\(.InstanceId)\",name=\"\($n|esc)\"} \(if .State.Name=="running" then 1 else 0 end)",
      (if .State.Name=="running" then "aws_ec2_running_since_timestamp{region=\"\($r)\",instance_id=\"\(.InstanceId)\",name=\"\($n|esc)\"} \(.LaunchTime|ts)" else empty end)' "$T/i.json" >> "$M"
    sec "$R" instances 1
    # CPU for running instances (last 15 minutes)
    for id in $(jq -r '.Reservations[].Instances[] | select(.State.Name=="running") | .InstanceId' "$T/i.json"); do
      v=$(aws cloudwatch get-metric-statistics "${A[@]}" --namespace AWS/EC2 --metric-name CPUUtilization --dimensions Name=InstanceId,Value="$id" \
          --start-time "$(date -u -d '-15 min' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period 300 --statistics Average 2>/dev/null | jq -r '[.Datapoints[].Average] | if length>0 then add/length else empty end')
      [ -n "$v" ] && echo "aws_ec2_cpu_percent{region=\"$R\",instance_id=\"$id\"} $v" >> "$M"
    done
  else log "WARN $R instances: $(head -c 200 "$T/err")"; sec "$R" instances 0; fi
  if aws ec2 describe-volumes "${A[@]}" > "$T/v.json" 2>"$T/err"; then
    jq -r --arg r "$R" "$JQ"'.Volumes[] | "aws_ebs_volume_info{region=\"\($r)\",volume_id=\"\(.VolumeId)\",instance_id=\"\(.Attachments[0].InstanceId // "")\",device=\"\(.Attachments[0].Device // "")\",type=\"\(.VolumeType)\",encrypted=\"\(.Encrypted)\",backup_tag=\"\(tag("Backup")|esc)\",name=\"\(tag("Name")|esc)\"} \(.Size)"' "$T/v.json" >> "$M"
    sec "$R" volumes 1
  else log "WARN $R volumes: $(head -c 200 "$T/err")"; sec "$R" volumes 0; fi
  if aws ec2 describe-snapshots "${A[@]}" --owner-ids self > "$T/s.json" 2>"$T/err"; then
    jq -r --arg r "$R" "$JQ"'[.Snapshots[] | select(.State=="completed")] | group_by(.VolumeId)[] | (max_by(.StartTime)) as $l |
      "aws_ebs_snapshot_latest_timestamp{region=\"\($r)\",volume_id=\"\($l.VolumeId)\",backup_tag=\"\($l | tag("Backup") | esc)\",policy=\"\($l | tag("aws:dlm:lifecycle-policy-id"))\"} \($l.StartTime|ts)",
      "aws_ebs_snapshot_count{region=\"\($r)\",volume_id=\"\($l.VolumeId)\"} \(length)",
      "aws_ebs_snapshot_bytes{region=\"\($r)\",volume_id=\"\($l.VolumeId)\"} \(($l.VolumeSize // 0) * 1073741824)"' "$T/s.json" >> "$M"
    jq -r --arg r "$R" '"aws_ebs_snapshot_pending{region=\"\($r)\"} \([.Snapshots[] | select(.State=="pending")] | length)"' "$T/s.json" >> "$M"
    sec "$R" snapshots 1
  else log "WARN $R snapshots: $(head -c 200 "$T/err")"; sec "$R" snapshots 0; fi
  if aws dlm get-lifecycle-policies "${A[@]}" > "$T/d.json" 2>"$T/err"; then
    jq -r --arg r "$R" "$JQ"'.Policies[]? | "aws_dlm_policy_enabled{region=\"\($r)\",policy_id=\"\(.PolicyId)\",description=\"\(.Description|esc)\"} \(if .State=="ENABLED" then 1 else 0 end)"' "$T/d.json" >> "$M"
    sec "$R" dlm 1
  else log "WARN $R dlm: $(head -c 200 "$T/err")"; sec "$R" dlm 0; fi
  if aws rbin list-rules "${A[@]}" --resource-type EBS_SNAPSHOT > "$T/b.json" 2>"$T/err"; then
    jq -r --arg r "$R" '.Rules[]? | "aws_rbin_rule_retention_days{region=\"\($r)\",rule=\"\(.Identifier)\",status=\"\(.Status // "")\"} \(.RetentionPeriod.RetentionPeriodValue)"' "$T/b.json" >> "$M"
    sec "$R" recycle_bin 1
  else log "WARN $R recycle bin: $(head -c 200 "$T/err")"; sec "$R" recycle_bin 0; fi
done
fi
[ "$OK" = 1 ] || : > "$M"
echo "aws_up $OK" >> "$M"; echo "aws_collector_last_run_timestamp $(date +%s)" >> "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$DEBUG" = "--debug" ]; then cat "$M"; exit 0; fi
CODE=$(curl -s --max-time 30 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/aws")
case "$CODE" in 2*) log "pushed $(wc -l < "$M") series";; *) log "push failed (HTTP $CODE): $(head -c 200 "$T/resp")"; exit 1;; esac
