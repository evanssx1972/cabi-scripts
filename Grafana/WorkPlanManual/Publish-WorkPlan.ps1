<#
.SYNOPSIS
    Publishes the IT Operations work plan to the Grafana dashboard (manual refresh).

.DESCRIPTION
    Run it after saving the work plan workbook. It:
      1. copies the workbook (works while it is open in Excel - it reads the last SAVED version)
      2. reads the Work plan, Trend, Capacity and Compliance tabs (no Excel or modules needed)
      3. checks the data looks right (refuses to publish if a column has moved or a tab is missing)
      4. works out every panel's figures and writes them as small CSV files
      5. pushes them to ConfigMap monitoring/workplan-data on the on-prem cluster with kubectl.
         Grafana shows the new figures within about a minute.

    Nothing in the workbook or SharePoint is changed.

.PARAMETER WorkbookPath
    The workbook. Defaults to the synced Team Planning folder.

.PARAMETER Kubeconfig
    The publish-only key made by setup-on-master.sh (can update the work plan data and nothing else).
    Default: %USERPROFILE%\.kube\workplan-publisher.yaml - if that file exists it is used automatically.

.PARAMETER Context
    Only if you have no publish-only key: a kubectl context of the ON-PREM cluster. Defaults to the current
    context, which is shown and must be confirmed - so the data never lands in AKS by mistake.

.PARAMETER NoPush
    Only write the CSVs (to -OutFolder) - for checking, or if kubectl is not available.

.EXAMPLE
    .\Publish-WorkPlan.ps1
.EXAMPLE
    .\Publish-WorkPlan.ps1 -Context onprem-admin@kubernetes
.EXAMPLE
    .\Publish-WorkPlan.ps1 -NoPush -OutFolder C:\Temp\workplan

.NOTES
    Windows PowerShell 5.1 or PowerShell 7. Needs kubectl with access to the on-prem cluster (namespace monitoring).
    Column positions match workplan-dashboard-export.py, the script that built the original dashboard.
#>
[CmdletBinding()]
param(
    [string] $WorkbookPath,
    [string] $Kubeconfig = (Join-Path $HOME '.kube\workplan-publisher.yaml'),   # publish-only key from setup-on-master.sh
    [string] $Context,
    [string] $Namespace = 'monitoring',
    [string] $OutFolder = (Join-Path ([IO.Path]::GetTempPath()) 'workplan-publish'),
    [int]    $MinTasks = 20,
    # Link for each task ID in the dashboard; {0} = the PlannerTaskId from the 'Planner sync' tab.
    # To check: open a task in Planner, Copy link to task, and compare.
    [string] $PlannerTaskUrl = 'https://tasks.office.com/cabi.org/Home/Task/{0}',
    [switch] $NoPush,
    [switch] $Force          # skip the context confirmation prompt
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture

# ------------------------------------------------------------------ find the workbook
if (-not $WorkbookPath) {
    $guess = Join-Path $env:USERPROFILE 'OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx'
    if ($env:USERPROFILE -and (Test-Path $guess)) { $WorkbookPath = $guess }
    else { throw 'Add -WorkbookPath (the IT_Operations_Work_Plan_2026-2027.xlsx workbook).' }
}
$WorkbookPath = (Resolve-Path $WorkbookPath).Path
$wbInfo = Get-Item $WorkbookPath
Write-Host "Workbook: $WorkbookPath (saved $($wbInfo.LastWriteTime.ToString('ddd dd MMM HH:mm')))" -ForegroundColor Cyan

# ------------------------------------------------------------------ minimal .xlsx reader (cached values, no Excel needed)
function Read-XlsxSheets([string] $Path, [string[]] $Names) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        $readXml = {
            param($entryName)
            $e = $zip.GetEntry($entryName); if (-not $e) { return $null }
            $sr = New-Object IO.StreamReader($e.Open())
            try { $x = New-Object Xml.XmlDocument; $x.LoadXml($sr.ReadToEnd()); $x } finally { $sr.Dispose() }
        }
        $wb   = & $readXml 'xl/workbook.xml'
        $rels = & $readXml 'xl/_rels/workbook.xml.rels'
        $shared = New-Object 'System.Collections.Generic.List[string]'
        $sx = & $readXml 'xl/sharedStrings.xml'
        if ($sx) {
            foreach ($si in $sx.DocumentElement.ChildNodes) {
                if ($si.LocalName -ne 'si') { continue }
                $parts = $si.SelectNodes(".//*[local-name()='t'][not(ancestor::*[local-name()='rPh'])]")
                $shared.Add((($parts | ForEach-Object { $_.InnerText }) -join ''))
            }
        }
        $relTarget = @{}
        foreach ($r in $rels.DocumentElement.ChildNodes) { if ($r.LocalName -eq 'Relationship') { $relTarget[$r.GetAttribute('Id')] = $r.GetAttribute('Target') } }
        $rNs = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
        $result = @{}
        foreach ($s in $wb.SelectNodes("//*[local-name()='sheet']")) {
            $name = $s.GetAttribute('name')
            if ($Names -notcontains $name) { continue }
            $t = $relTarget[$s.GetAttribute('id', $rNs)]
            $entry = if ($t.StartsWith('/')) { $t.TrimStart('/') } else { 'xl/' + $t }
            $sheet = & $readXml $entry
            $grid = @{}     # row number -> @{ column number -> value }
            foreach ($row in $sheet.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']")) {
                $rn = [int]$row.GetAttribute('r'); $cells = @{}; $auto = 0
                foreach ($c in $row.ChildNodes) {
                    if ($c.LocalName -ne 'c') { continue }
                    $ref = $c.GetAttribute('r')
                    if ($ref) {
                        $letters = ($ref -replace '\d', '').ToUpper(); $col = 0
                        foreach ($ch in $letters.ToCharArray()) { $col = $col * 26 + ([int]$ch - 64) }
                    } else { $col = $auto + 1 }
                    $auto = $col
                    $type = $c.GetAttribute('t')
                    $vNode = $c.SelectSingleNode("*[local-name()='v']")
                    $v = if ($vNode) { $vNode.InnerText } else { $null }
                    $val = switch ($type) {
                        's'         { if ($null -ne $v) { $shared[[int]$v] } }
                        'str'       { $v }
                        'inlineStr' { (($c.SelectNodes(".//*[local-name()='t']") | ForEach-Object { $_.InnerText }) -join '') }
                        'b'         { $v -eq '1' }
                        'e'         { $null }       # #N/A, #REF! ... treated as empty
                        default     { if ($null -ne $v -and $v -ne '') { [double]::Parse($v, $inv) } }
                    }
                    if ($null -ne $val -and "$val" -ne '') { $cells[$col] = $val }
                }
                $grid[$rn] = $cells
            }
            $result[$name] = $grid
        }
        return $result
    } finally { $zip.Dispose() }
}

function Get-Cell($grid, [int]$r, [int]$c) { if ($grid.ContainsKey($r) -and $grid[$r].ContainsKey($c)) { $grid[$r][$c] } }
function To-Text($v) { if ($null -eq $v) { '' } else { "$v".Trim() } }
function To-Date($v) {
    if ($null -eq $v -or "$v" -eq '') { return $null }
    if ($v -is [double]) { if ($v -gt 20000 -and $v -lt 80000) { return [datetime]::FromOADate($v).Date } else { return $null } }
    $d = [datetime]::MinValue
    foreach ($f in 'yyyy-MM-dd', 'dd/MM/yyyy', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM') { if ([datetime]::TryParseExact("$v".Trim(), $f, $inv, 'None', [ref]$d)) { return $d } }
    return $null
}
function To-Num($v) { if ($v -is [double]) { return $v }; $n = 0.0; if ([double]::TryParse(("$v" -replace '[,%]', ''), [Globalization.NumberStyles]::Float, $inv, [ref]$n)) { $n } else { $null } }
function Fmt-Date($d) { if ($d) { $d.ToString('yyyy-MM-dd', $inv) } else { '' } }
function Fmt-Num($n, [int]$dp = 1) { if ($null -eq $n) { '' } else { [math]::Round([double]$n, $dp, [MidpointRounding]::AwayFromZero).ToString($inv) } }

# ------------------------------------------------------------------ read
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('workplan-' + [guid]::NewGuid().ToString('N') + '.xlsx')
Copy-Item -LiteralPath $WorkbookPath -Destination $tmp
try { $sheets = Read-XlsxSheets $tmp @('Work plan', 'Trend', 'Capacity', 'Compliance', 'Planner sync') }
finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
$missing = @('Work plan', 'Trend', 'Capacity', 'Compliance' | Where-Object { -not $sheets.ContainsKey($_) })
if ($missing) { throw "Workbook is missing tab(s): $($missing -join ', ')" }

# Work plan: data from row 5. A=ID B=Workstream C=Task D=Source E=Owner F=Support G=Start H=Due I=Due quarter
# J=Effort K=Priority L=Status ... R=Health S=Team goal ("Goal N: ...")
$g = $sheets['Work plan']
$tasks = foreach ($r in ($g.Keys | Where-Object { $_ -ge 5 } | Sort-Object)) {
    $id = To-Text (Get-Cell $g $r 1)
    if ($id -notmatch '^W\d{3,4}$') { continue }
    [pscustomobject]@{
        id = $id; workstream = To-Text (Get-Cell $g $r 2); task = To-Text (Get-Cell $g $r 3); source = To-Text (Get-Cell $g $r 4)
        owner = To-Text (Get-Cell $g $r 5); support = To-Text (Get-Cell $g $r 6)
        start = To-Date (Get-Cell $g $r 7); due = To-Date (Get-Cell $g $r 8); due_quarter = To-Text (Get-Cell $g $r 9)
        effort_days = To-Num (Get-Cell $g $r 10); priority = To-Text (Get-Cell $g $r 11); status = To-Text (Get-Cell $g $r 12)
        health = To-Text (Get-Cell $g $r 18); goal = ((To-Text (Get-Cell $g $r 19)) -split ':')[0].Trim()
    }
}
$tasks = @($tasks)

# Trend: B=month C=opened D=closed F=open at month end, from row 5
$g = $sheets['Trend']
$trend = @(foreach ($r in ($g.Keys | Where-Object { $_ -ge 5 } | Sort-Object)) {
    $m = To-Date (Get-Cell $g $r 2)
    if (-not $m -or -not ((Get-Cell $g $r 2) -is [double])) { continue }
    [pscustomobject]@{ month = $m; opened = To-Num (Get-Cell $g $r 3); closed = To-Num (Get-Cell $g $r 4); open = To-Num (Get-Cell $g $r 6) }
})

# Capacity: block under "By quarter": header row of "<quarter> planned" / "<quarter> available" pairs, one row per person
$g = $sheets['Capacity']
$capacity = @()
$startRow = $g.Keys | Sort-Object | Where-Object { (To-Text (Get-Cell $g $_ 1)) -like 'By quarter*' } | Select-Object -First 1
if ($startRow) {
    $hdr = $g[$startRow + 1]
    $r = $startRow + 2
    while ($g.ContainsKey($r)) {
        $person = To-Text (Get-Cell $g $r 1)
        if (-not $person -or $person -eq 'Total' -or -not ((Get-Cell $g $r 2) -is [double])) { break }
        foreach ($c in ($hdr.Keys | Sort-Object)) {
            $h = To-Text $hdr[$c]
            if ($h -like '* planned') {
                $p = To-Num (Get-Cell $g $r $c); $a = To-Num (Get-Cell $g $r ($c + 1))
                if ($a) { $capacity += [pscustomobject]@{ person = $person; quarter = $h -replace ' planned$', ''; planned = $p; available = $a; utilisation = $p / $a } }
            }
        }
        $r++
    }
}

# Compliance: A=date B=obligation C=type D=owner H=linked task I=status, from row 5
$g = $sheets['Compliance']
$compliance = @(foreach ($r in ($g.Keys | Where-Object { $_ -ge 5 } | Sort-Object)) {
    $ob = To-Text (Get-Cell $g $r 2); if (-not $ob) { continue }
    $link = To-Text (Get-Cell $g $r 8)
    [pscustomobject]@{ date = To-Date (Get-Cell $g $r 1); obligation = $ob; type = To-Text (Get-Cell $g $r 3); owner = To-Text (Get-Cell $g $r 4)
                       linked_task = $(if ($link -match '^(W\d{3,4})') { $Matches[1] } else { '' }); status = To-Text (Get-Cell $g $r 9) }
})

# Planner sync tab (optional): header row has "ID" and "PlannerTaskId" -> a Planner link per task
$plannerUrl = @{}
if ($sheets.ContainsKey('Planner sync')) {
    $g = $sheets['Planner sync']
    $hdrRow = $g.Keys | Sort-Object | Where-Object { $_ -le 10 -and ($g[$_].Values | ForEach-Object { To-Text $_ }) -contains 'PlannerTaskId' } | Select-Object -First 1
    if ($hdrRow) {
        $idCol = ($g[$hdrRow].Keys | Where-Object { (To-Text $g[$hdrRow][$_]) -eq 'ID' } | Select-Object -First 1)
        $ptCol = ($g[$hdrRow].Keys | Where-Object { (To-Text $g[$hdrRow][$_]) -eq 'PlannerTaskId' } | Select-Object -First 1)
        if ($idCol -and $ptCol) {
            foreach ($r in ($g.Keys | Where-Object { $_ -gt $hdrRow })) {
                $id = To-Text (Get-Cell $g $r $idCol)
                $pt = (To-Text (Get-Cell $g $r $ptCol)).TrimStart("'").Trim()
                if ($pt -match '^="(.*)"$') { $pt = $Matches[1] }
                if ($id -match '^W\d{3,4}$' -and $pt -match '^[A-Za-z0-9_-]{20,}$') { $plannerUrl[$id] = $PlannerTaskUrl -f [uri]::EscapeDataString($pt) }
            }
        }
    }
}
if ($plannerUrl.Count) { Write-Host "Planner links: $($plannerUrl.Count) tasks" } else { Write-Warning "No Planner task IDs found on the 'Planner sync' tab - task names will not link to Planner." }
function Get-PlannerUrl([string]$id) { if ($id -and $plannerUrl.ContainsKey($id)) { $plannerUrl[$id] } else { '' } }

# ------------------------------------------------------------------ sanity checks (nothing is published if these fail)
$problems = @()
if ($tasks.Count -lt $MinTasks) { $problems += "only $($tasks.Count) tasks found (expected at least $MinTasks) - has the Work plan layout changed?" }
$dupes = @($tasks | Group-Object id | Where-Object Count -gt 1 | ForEach-Object Name)
if ($dupes) { $problems += "duplicate task IDs: $($dupes[0..9] -join ', ')" }
if ($tasks.Count -and @($tasks | Where-Object { -not $_.status }).Count -gt $tasks.Count / 2) { $problems += 'most tasks have no Status - wrong column?' }
if ($tasks.Count -and @($tasks | Where-Object { -not $_.health }).Count -gt $tasks.Count / 2) { $problems += 'most tasks have no Health - saved without recalculating, or column moved?' }
if ($problems) { throw "Not published - the work plan failed its checks:`n  - $($problems -join "`n  - ")" }
foreach ($n in 'trend', 'capacity', 'compliance') { if (-not (Get-Variable $n -ValueOnly).Count) { Write-Warning "No $n rows found - check the $n tab." } }

# ------------------------------------------------------------------ work out each panel's data
$ACTIVE = 'Not started', 'In progress', 'Blocked'
$ATT    = 'Overdue', 'Blocked', 'Late start', 'Planner date missed'
$HEALTH = 'Overdue', 'Blocked', 'Late start', 'Planner date missed', 'Later than Planner', 'Due soon', 'On track', 'Done'
$STATUS = 'Not started', 'In progress', 'Blocked', 'Deferred', 'Done'
$GOALS  = [ordered]@{ 'Goal 1' = 'Availability and resilience'; 'Goal 2' = 'Cyber security and compliance'; 'Goal 3' = 'Modernise platforms'
                      'Goal 4' = 'Service management and efficiency'; 'Goal 5' = 'Team capability and planning' }
$today = (Get-Date).Date
$cnt = { param($f) @($tasks | Where-Object $f).Count }

$out = [ordered]@{}
$out['kpis.csv'] = @([pscustomobject][ordered]@{
    active = & $cnt { $_.status -in $ACTIVE }; in_progress = & $cnt { $_.status -eq 'In progress' }
    attention = & $cnt { $_.health -in $ATT }; overdue = & $cnt { $_.health -eq 'Overdue' }; blocked = & $cnt { $_.status -eq 'Blocked' }
    due_soon = & $cnt { $_.health -eq 'Due soon' }; done = & $cnt { $_.status -eq 'Done' }; deferred = & $cnt { $_.status -eq 'Deferred' }
    total = $tasks.Count })
$out['attention.csv'] = @($tasks | Where-Object { $_.health -in $ATT } |
    Sort-Object @{ e = { [array]::IndexOf($HEALTH, $_.health) } }, @{ e = { if ($_.due) { $_.due } else { [datetime]::MaxValue } } } |
    ForEach-Object { [pscustomobject][ordered]@{ id = $_.id; task = $_.task; owner = $_.owner; workstream = $_.workstream; due = Fmt-Date $_.due; health = $_.health; status = $_.status; planner_url = Get-PlannerUrl $_.id } })
$out['due_soon.csv'] = @($tasks | Where-Object { $_.health -eq 'Due soon' } | Sort-Object @{ e = { if ($_.due) { $_.due } else { [datetime]::MaxValue } } }, id |
    ForEach-Object { [pscustomobject][ordered]@{ due = Fmt-Date $_.due; id = $_.id; task = $_.task; owner = $_.owner; status = $_.status; planner_url = Get-PlannerUrl $_.id } })
$out['by_health.csv'] = @($HEALTH | ForEach-Object { $h = $_; [pscustomobject][ordered]@{ health = $h; tasks = & $cnt { $_.health -eq $h } } })
$out['by_goal.csv'] = @($GOALS.Keys | ForEach-Object { $k = $_
    [pscustomobject][ordered]@{ goal = "${k}: $($GOALS[$k])"; done = & $cnt { $_.goal -eq $k -and $_.status -eq 'Done' }; not_done = & $cnt { $_.goal -eq $k -and $_.status -ne 'Done' } } })
$out['by_owner_status.csv'] = @($tasks | Group-Object { if ($_.owner) { $_.owner } else { '(no owner)' } } | Sort-Object Count -Descending | ForEach-Object {
    $o = [ordered]@{ owner = $_.Name }; $grp = $_.Group
    foreach ($s in $STATUS) { $o[$s] = @($grp | Where-Object status -eq $s).Count }
    [pscustomobject]$o })
$out['by_quarter.csv'] = @($tasks | Where-Object { $_.status -in $ACTIVE -and $_.due_quarter } | Group-Object due_quarter | Sort-Object Name | ForEach-Object {
    $grp = $_.Group
    [pscustomobject][ordered]@{ quarter = $_.Name; not_started = @($grp | Where-Object status -eq 'Not started').Count
                                in_progress = @($grp | Where-Object status -eq 'In progress').Count; blocked = @($grp | Where-Object status -eq 'Blocked').Count } })
$out['trend.csv'] = @($trend | Sort-Object month | ForEach-Object {
    [pscustomobject][ordered]@{ month = $_.month.ToString('MMM yy', $inv); opened = Fmt-Num $_.opened 0; closed = Fmt-Num $_.closed 0; open_at_month_end = Fmt-Num $_.open 0 } })
$quarters = @($capacity | ForEach-Object quarter | Sort-Object -Unique)
$curQ = $quarters | Select-Object -First 1
$out['capacity_current.csv'] = @($capacity | Where-Object quarter -eq $curQ | Sort-Object utilisation -Descending | ForEach-Object {
    [pscustomobject][ordered]@{ person = $_.person; planned = Fmt-Num $_.planned; available = Fmt-Num $_.available; utilisation_pct = Fmt-Num (100 * $_.utilisation) 0 } })
$out['capacity.csv'] = @($capacity | Sort-Object quarter, person | ForEach-Object {
    [pscustomobject][ordered]@{ person = $_.person; quarter = $_.quarter; planned = Fmt-Num $_.planned; available = Fmt-Num $_.available; utilisation_pct = Fmt-Num (100 * $_.utilisation) 0 } })
$out['compliance.csv'] = @($compliance | Where-Object { $_.date -and $_.date -ge $today.AddDays(-14) -and $_.date -le $today.AddDays(120) } | Sort-Object date | ForEach-Object {
    [pscustomobject][ordered]@{ date = Fmt-Date $_.date; days_to_go = [int]($_.date - $today).TotalDays; obligation = $_.obligation; type = $_.type; owner = $_.owner; linked_task = $_.linked_task; status = $_.status; task_url = Get-PlannerUrl $_.linked_task } })
$out['tasks.csv'] = @($tasks | ForEach-Object {
    [pscustomobject][ordered]@{ id = $_.id; workstream = $_.workstream; task = $_.task; owner = $_.owner; support = $_.support; start = Fmt-Date $_.start; due = Fmt-Date $_.due
                                due_quarter = $_.due_quarter; effort_days = Fmt-Num $_.effort_days 2; priority = $_.priority; status = $_.status; health = $_.health; goal = $_.goal; source = $_.source; planner_url = Get-PlannerUrl $_.id } })
$out['meta.csv'] = @([pscustomobject][ordered]@{
    published = (Get-Date).ToString('ddd dd MMM HH:mm', $inv); workbook_saved = $wbInfo.LastWriteTime.ToString('ddd dd MMM HH:mm', $inv)
    published_by = $env:USERNAME; tasks = $tasks.Count; capacity_quarter = $curQ })

# Monthly summary for the Director scorecard: the newest monthly\summary-yyyy-MM.txt (written by the monthly Claude task
# from Get-MonthlyFacts.ps1's figures). Missing = a placeholder row, so the panel never errors.
$sumFile = Get-ChildItem (Join-Path $PSScriptRoot 'monthly') -Filter 'summary-*.txt' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
$out['summary.csv'] = @(if ($sumFile) {
    $txt = ([IO.File]::ReadAllText($sumFile.FullName) -replace '\s+', ' ').Trim()
    $mon = [datetime]::ParseExact(($sumFile.BaseName -replace '^summary-', ''), 'yyyy-MM', $inv)
    [pscustomobject][ordered]@{ month = $mon.ToString('MMMM yyyy', $inv); summary = $txt; written = $sumFile.LastWriteTime.ToString('dd MMM yyyy', $inv) }
} else {
    [pscustomobject][ordered]@{ month = ''; summary = 'No monthly summary yet - the first one is written on the 1st of next month.'; written = '' }
})

# ------------------------------------------------------------------ write the CSVs (UTF-8 without BOM, same in 5.1 and 7)
if (Test-Path $OutFolder) { Get-ChildItem $OutFolder -Filter *.csv | Remove-Item -Force } else { New-Item -ItemType Directory -Path $OutFolder | Out-Null }
$utf8 = New-Object Text.UTF8Encoding($false)
foreach ($name in $out.Keys) {
    $rows = $out[$name]
    $lines = if ($rows.Count) { @($rows | ConvertTo-Csv -NoTypeInformation) } else { @() }
    [IO.File]::WriteAllText((Join-Path $OutFolder $name), (($lines -join "`n") + "`n"), $utf8)
}
$k = $out['kpis.csv'][0]
Write-Host ("Read {0} tasks: {1} active, {2} need attention, {3} due in 3 weeks, {4} done. Trend {5}, capacity {6}, compliance {7} rows." -f `
    $tasks.Count, $k.active, $k.attention, $k.due_soon, $k.done, $trend.Count, $capacity.Count, $compliance.Count) -ForegroundColor Green
Write-Host "CSVs written to $OutFolder"
if ($NoPush) { return }

# ------------------------------------------------------------------ push to the cluster
$kubectl = (Get-Command kubectl -ErrorAction SilentlyContinue).Source
if (-not $kubectl) { foreach ($p in 'C:\Tools\kubectl.exe', 'C:\Scripts\kubectl.exe') { if (Test-Path $p) { $kubectl = $p; break } } }
if (-not $kubectl) { throw 'kubectl not found. Install it (winget install Kubernetes.kubectl) or use -NoPush.' }
$ctxArgs = @()
if ($Kubeconfig -and (Test-Path $Kubeconfig)) {
    $ctxArgs = @('--kubeconfig', (Resolve-Path $Kubeconfig).Path)
    Write-Host "Using the publish-only key $Kubeconfig"
} elseif ($Context) { $ctxArgs = @('--context', $Context) }
else {
    $cur = & { $ErrorActionPreference = 'Continue'; & $kubectl config current-context 2>$null }
    if (-not $cur) { throw "No publish-only key at $Kubeconfig and no kubectl context - run setup-on-master.sh and copy the key (README)." }
    if (-not $Force) {
        $ans = Read-Host "No publish-only key found. Publish to kubectl context '$cur' (must be the ON-PREM cluster)? Y/N"
        if ($ans -notmatch '^[Yy]') { Write-Host 'Cancelled.'; return }
    }
}
$cm = [ordered]@{ apiVersion = 'v1'; kind = 'ConfigMap'
                  metadata = [ordered]@{ name = 'workplan-data'; namespace = $Namespace; labels = @{ 'app.kubernetes.io/name' = 'workplan-files' }
                                         annotations = @{ 'cabi/published' = (Get-Date).ToString('s'); 'cabi/published-by' = $env:USERNAME } }
                  data = [ordered]@{} }
foreach ($name in $out.Keys) { $cm.data[$name] = [IO.File]::ReadAllText((Join-Path $OutFolder $name), $utf8) }
$manifest = Join-Path $OutFolder 'workplan-data.json'
[IO.File]::WriteAllText($manifest, ($cm | ConvertTo-Json -Depth 6), $utf8)
$size = (Get-Item $manifest).Length
if ($size -gt 900KB) { throw "Data is $([math]::Round($size / 1KB)) KB - over the ConfigMap limit. Ask for the dashboard to be moved to a database." }
& $kubectl @ctxArgs apply --server-side --force-conflicts --field-manager=publish-workplan -f $manifest
if ($LASTEXITCODE -ne 0) { throw "kubectl apply failed (exit $LASTEXITCODE). VPN on? Is the key still valid (see README, troubleshooting)?" }
Remove-Item $manifest -Force
Write-Host "Published. The dashboard updates within about a minute: https://internal-grafana.cabi.org/d/cabi-workplan" -ForegroundColor Green
