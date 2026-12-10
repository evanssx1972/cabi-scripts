#!/usr/bin/env python3
"""AKS health summary (aks-health-summary.sh): say WHY there is no container log data.
When the Log Analytics workspace hits its daily cap, Azure drops all new data until the cap resets.
The report then showed  Log Floods = UNKNOWN "no container log data for the last 15 min"  and
Log Ingestion = DEGRADED - nothing said that container logging had stopped. This changes:
  - Log Ingestion -> FAILED "OVER DAILY CAP (x GB) - new logs dropped until HH:MM UTC" when the
                     workspace reports dataIngestionStatus = OverQuota
  - Log Floods    -> UNKNOWN with the real reason: over the cap / log search failed / no rows although
                     the workspace is accepting data (= check the ama-logs agent)
Backs up the script first; safe to re-run (does nothing if already applied).
   python3 patch-aks-health-logcap.py [path]            show what would change
   python3 patch-aks-health-logcap.py [path] --apply    back up and save
Default path: /home/its/scripts/aks-health-summary.sh"""
import difflib, shutil, sys, time

args = [a for a in sys.argv[1:] if a != '--apply']
APPLY = '--apply' in sys.argv
PATH = args[0] if args else '/home/its/scripts/aks-health-summary.sh'
MARK = '# logcap-patch'

REPL = [
# 1. Log Ingestion: flag the cap being hit (status + reset time come from the workspace we already read)
('''    record platform "Log Ingestion" "$LA_ST" "$LA_DETAIL"
fi''',
'''    ''' + MARK + ''': the workspace stops accepting data once the daily cap is reached
    LA_INGEST=$(jq -r '.workspaceCapping.dataIngestionStatus // "?"' <<<"$LA_WS_JSON")
    LA_RESET=$(jq -r '(.workspaceCapping.quotaNextResetTime // "") | .[11:16]' <<<"$LA_WS_JSON")
    LA_CAPGB=$(jq -r '.workspaceCapping.dailyQuotaGb // "?"' <<<"$LA_WS_JSON")
    if [[ $LA_INGEST == OverQuota ]]; then
        LA_ST=FAILED
        LA_DETAIL="OVER DAILY CAP (${LA_CAPGB} GB) - new logs are being dropped until ${LA_RESET:-reset} UTC · $LA_DETAIL"
    fi
    record platform "Log Ingestion" "$LA_ST" "$LA_DETAIL"
fi'''),
# 2. Log Floods: keep the query's exit code so a failed search is not mistaken for "no data"
('''LOG_TOP=$(la_search 'ContainerLogV2
| summarize Lines = count() by Namespace = PodNamespace, PodName
| top 10 by Lines' PT15M | jq -r''',
'''LOG_RAW=$(la_search 'ContainerLogV2
| summarize Lines = count() by Namespace = PodNamespace, PodName
| top 10 by Lines' PT15M); LOG_RC=$?   ''' + MARK + '''
LOG_TOP=$(jq -r'''),
('''    | [(.Namespace // "?"), (.PodName // "?"), $l, (if $l >= $t then "FLOOD" else "OK" end)] | @tsv' 2>/dev/null)''',
'''    | [(.Namespace // "?"), (.PodName // "?"), $l, (if $l >= $t then "FLOOD" else "OK" end)] | @tsv' <<<"$LOG_RAW" 2>/dev/null)'''),
# 3. Log Floods: give the reason instead of a bare UNKNOWN
('''if [[ -z $LOG_TOP ]]; then record platform "Log Floods" "UNKNOWN" "no container log data for the last 15 min"''',
'''if [[ -z $LOG_TOP && ${LA_INGEST:-} == OverQuota ]]; then record platform "Log Floods" "UNKNOWN" "not checked - workspace is over its ${LA_CAPGB:-?} GB daily cap, container logs dropped until ${LA_RESET:-reset} UTC (see Log Ingestion)"
elif [[ -z $LOG_TOP ]] && (( LOG_RC != 0 )); then record platform "Log Floods" "UNKNOWN" "log search query failed - see errors.txt"
elif [[ -z $LOG_TOP ]]; then record platform "Log Floods" "UNKNOWN" "no container log rows in the last 15 min although the workspace is accepting data - check the ama-logs pods"'''),
]

src = open(PATH, encoding='utf-8').read()
if MARK in src:
    print(f'{PATH}: already patched - nothing to do'); sys.exit(0)
new = src
for old, rep in REPL:
    n = new.count(old)
    if n != 1:
        sys.exit(f'Expected 1 match, found {n} - script has changed, not patching. Looking for:\n{old[:200]}')
    new = new.replace(old, rep)

sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), new.splitlines(True), PATH, PATH + ' (patched)'))
if not APPLY:
    print('\nDry run - re-run with --apply to save'); sys.exit(0)
bak = f'{PATH}.bak-{time.strftime("%Y%m%d-%H%M%S")}'
shutil.copy2(PATH, bak)
open(PATH, 'w', encoding='utf-8').write(new)
print(f'\nSaved. Backup: {bak}\nCheck syntax with:  bash -n {PATH}')
