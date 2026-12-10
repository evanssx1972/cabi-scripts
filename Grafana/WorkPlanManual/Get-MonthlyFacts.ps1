<#
.SYNOPSIS
    Gathers last month's IT Operations figures into one JSON file, for the monthly summary on the Director scorecard.

.DESCRIPTION
    Runs on the 1st of each month (Windows scheduled task, -Install). Reads, without changing anything:
      - the work plan workbook: 'Planner import' (tasks, completed dates), 'Changes import' (change requests),
        'Capacity' (this quarter's planned vs available days)
      - Freshservice (read-only API, IT workspace): tickets raised / resolved last month, open now, past due now
      - the IT maintenance calendar (optional): activities in the coming month
    and writes  <OutFolder>\facts-<yyyy-MM>.json  (yyyy-MM = the month being summarised).

    A monthly Claude scheduled task reads that file and writes summary-<yyyy-MM>.txt next to it.
    Publish-WorkPlan.ps1 then puts the latest summary on the Director scorecard (summary.csv).

.EXAMPLE
    .\Get-MonthlyFacts.ps1                      # last month
    .\Get-MonthlyFacts.ps1 -Month 2026-10       # a specific month
    .\Get-MonthlyFacts.ps1 -Install             # Windows scheduled task: 1st of each month 07:30 (+ publish at 09:40)
#>
[CmdletBinding()]
param(
    [string] $Month,                                  # yyyy-MM to summarise; default = last month
    [string] $WorkbookPath = (Join-Path $env:USERPROFILE 'OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx'),
    [string] $MaintenancePath = 'C:\scripts\IT-Maintenance-Calendar-2026-2027.xlsx',
    [string] $OutFolder = (Join-Path $PSScriptRoot 'monthly'),
    [string] $FreshserviceDomain = 'cabinternational.freshservice.com',
    [int]    $Workspace = 4,
    [string] $ApiKeyPath = (Join-Path $env:USERPROFILE '.cabi-secrets\freshservice-key.txt'),
    [string[]] $Team = @('Steve Evans', 'Shawn Steele', 'Jamie Brown', 'Kieran Duffy', 'Manu Sharma', 'Edward Robinson', 'Ed Robinson'),
    [switch] $NoFreshservice,
    [switch] $Install
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if ($Install) {
    # Monthly triggers via schtasks.exe (the ScheduledTasks module has no monthly trigger). Runs as you, when logged on.
    $pub = Join-Path $PSScriptRoot 'Publish-WorkPlan.ps1'
    $jobs = @(
        @{ Name = 'CABI - Monthly summary 1 facts';   At = '07:30'; Cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`"" }
        @{ Name = 'CABI - Monthly summary 3 publish'; At = '09:40'; Cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$pub`"" }
    )
    foreach ($j in $jobs) {
        & schtasks.exe /Create /F /TN $j.Name /SC MONTHLY /D 1 /ST $j.At /TR $j.Cmd /IT | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "schtasks failed for '$($j.Name)'" }
        # catch up if the PC was off at the time
        try { Set-ScheduledTask -TaskName $j.Name -Settings (New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 20)) -ErrorAction Stop | Out-Null }
        catch { Write-Warning "$($j.Name): created, but 'run as soon as possible after a missed start' could not be set ($($_.Exception.Message)). Tick it in Task Scheduler > Settings if you want it." }
    }
    Write-Host 'Scheduled: facts on the 1st at 07:30, publish on the 1st at 09:40 (Claude writes the summary in between, at 08:40).' -ForegroundColor Green
    return
}

# ------------------------------------------------------------------ period
$today = (Get-Date).Date
$mStart = if ($Month) { [datetime]::ParseExact($Month, 'yyyy-MM', $inv) } else { (New-Object datetime $today.Year, $today.Month, 1).AddMonths(-1) }
$mEnd = $mStart.AddMonths(1)                          # exclusive
$next = $mEnd; $nextEnd = $next.AddMonths(1)
$monthKey = $mStart.ToString('yyyy-MM', $inv)
New-Item -ItemType Directory -Force -Path $OutFolder | Out-Null
function D($d) { if ($d) { $d.ToString('yyyy-MM-dd', $inv) } else { $null } }

# ------------------------------------------------------------------ xlsx reader (same as Publish-WorkPlan.ps1)
function Read-XlsxSheets([string] $Path, [string[]] $Names) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('facts-' + [guid]::NewGuid().ToString('N') + '.xlsx')
    Copy-Item -LiteralPath $Path -Destination $tmp
    $zip = [IO.Compression.ZipFile]::OpenRead($tmp)
    try {
        $readXml = { param($n) $e = $zip.GetEntry($n); if (-not $e) { return $null }; $sr = New-Object IO.StreamReader($e.Open()); try { $x = New-Object Xml.XmlDocument; $x.LoadXml($sr.ReadToEnd()); $x } finally { $sr.Dispose() } }
        $wb = & $readXml 'xl/workbook.xml'; $rels = & $readXml 'xl/_rels/workbook.xml.rels'
        $shared = New-Object 'System.Collections.Generic.List[string]'
        $sx = & $readXml 'xl/sharedStrings.xml'
        if ($sx) { foreach ($si in $sx.DocumentElement.ChildNodes) { if ($si.LocalName -eq 'si') { $shared.Add((($si.SelectNodes(".//*[local-name()='t'][not(ancestor::*[local-name()='rPh'])]") | ForEach-Object { $_.InnerText }) -join '')) } } }
        $relTarget = @{}; foreach ($r in $rels.DocumentElement.ChildNodes) { if ($r.LocalName -eq 'Relationship') { $relTarget[$r.GetAttribute('Id')] = $r.GetAttribute('Target') } }
        $rNs = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
        $result = @{}
        foreach ($s in $wb.SelectNodes("//*[local-name()='sheet']")) {
            $name = $s.GetAttribute('name'); if ($Names -notcontains $name) { continue }
            $t = $relTarget[$s.GetAttribute('id', $rNs)]; $entry = if ($t.StartsWith('/')) { $t.TrimStart('/') } else { 'xl/' + $t }
            $sheet = & $readXml $entry; $grid = @{}
            foreach ($row in $sheet.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']")) {
                $rn = [int]$row.GetAttribute('r'); $cells = @{}; $auto = 0
                foreach ($c in $row.ChildNodes) {
                    if ($c.LocalName -ne 'c') { continue }
                    $ref = $c.GetAttribute('r')
                    if ($ref) { $col = 0; foreach ($ch in (($ref -replace '\d', '').ToUpper()).ToCharArray()) { $col = $col * 26 + ([int]$ch - 64) } } else { $col = $auto + 1 }
                    $auto = $col; $type = $c.GetAttribute('t'); $vNode = $c.SelectSingleNode("*[local-name()='v']"); $v = if ($vNode) { $vNode.InnerText } else { $null }
                    $val = switch ($type) { 's' { if ($null -ne $v) { $shared[[int]$v] } } 'str' { $v } 'inlineStr' { (($c.SelectNodes(".//*[local-name()='t']") | ForEach-Object { $_.InnerText }) -join '') } 'b' { $v -eq '1' } 'e' { $null } default { if ($null -ne $v -and $v -ne '') { [double]::Parse($v, $inv) } } }
                    if ($null -ne $val -and "$val" -ne '') { $cells[$col] = $val }
                }
                $grid[$rn] = $cells
            }
            $result[$name] = $grid
        }
        $result
    } finally { $zip.Dispose(); Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
function Get-Cell($g, [int]$r, [int]$c) { if ($c -gt 0 -and $g.ContainsKey($r) -and $g[$r].ContainsKey($c)) { $g[$r][$c] } }
function To-Text($v) { if ($null -eq $v) { '' } else { "$v".Trim() } }
function To-Date($v) {
    if ($null -eq $v -or "$v" -eq '') { return $null }
    if ($v -is [double]) { if ($v -gt 20000 -and $v -lt 80000) { return [datetime]::FromOADate($v).Date } else { return $null } }
    $d = [datetime]::MinValue
    foreach ($f in 'yyyy-MM-dd', 'dd/MM/yyyy', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss') { if ([datetime]::TryParseExact("$v".Trim(), $f, $inv, 'None', [ref]$d)) { return $d.Date } }
    $null
}
function Get-Columns($g, [int]$hr, [string[]]$req, [string]$tab) {
    $m = @{}; if ($g.ContainsKey($hr)) { foreach ($c in $g[$hr].Keys) { $m[(To-Text $g[$hr][$c])] = $c } }
    $miss = @($req | Where-Object { -not $m.ContainsKey($_) }); if ($miss) { throw "'$tab' tab: no column(s) $($miss -join ', ') in row $hr" }; $m
}

$facts = [ordered]@{
    month_summarised = $mStart.ToString('MMMM yyyy', $inv); month_key = $monthKey
    period = [ordered]@{ from = D $mStart; to = D $mEnd.AddDays(-1) }
    look_ahead_month = $next.ToString('MMMM yyyy', $inv)
    generated = (Get-Date).ToString('s'); notes = @()
}

# ------------------------------------------------------------------ work plan
$wbInfo = Get-Item -LiteralPath $WorkbookPath
$facts.workbook_saved = $wbInfo.LastWriteTime.ToString('s')
$sh = Read-XlsxSheets $WorkbookPath @('Planner import', 'Changes import', 'Capacity')
$teamSet = @{}; foreach ($t in $Team) { $teamSet[$t.ToLower()] = $true }
$g = $sh['Planner import']
$pc = Get-Columns $g 1 @('Task Name', 'Bucket', 'Status', 'Assigned To', 'Start date', 'Due date', 'Completed Date', 'Created date') 'Planner import'
$tasks = @(foreach ($r in ($g.Keys | Where-Object { $_ -gt 1 } | Sort-Object)) {
    $title = To-Text (Get-Cell $g $r $pc['Task Name']); if (-not $title) { continue }
    $bucket = To-Text (Get-Cell $g $r $pc['Bucket']); if ($bucket -eq 'Documents') { continue }
    $who = @((To-Text (Get-Cell $g $r $pc['Assigned To'])) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^[0-9a-f]{8}-' })
    if (-not ($who | Where-Object { $teamSet.ContainsKey($_.ToLower()) })) { continue }      # core team only
    $status = To-Text (Get-Cell $g $r $pc['Status'])
    [pscustomobject]@{ title = $title; who = ($who -join ', '); bucket = $bucket; status = $status; done = $status -eq 'Completed'
                       start = To-Date (Get-Cell $g $r $pc['Start date']); due = To-Date (Get-Cell $g $r $pc['Due date'])
                       completed = To-Date (Get-Cell $g $r $pc['Completed Date']); created = To-Date (Get-Cell $g $r $pc['Created date']) }
})
$open = @($tasks | Where-Object { -not $_.done })
$doneM = @($tasks | Where-Object { $_.completed -and $_.completed -ge $mStart -and $_.completed -lt $mEnd } | Sort-Object completed)
$byPerson = [ordered]@{}
foreach ($p in ($Team | Where-Object { $_ -ne 'Ed Robinson' })) { $byPerson[$p] = @($doneM | Where-Object { ($_.who -split ', ') -contains $p }).Count }
$overdue = @($open | Where-Object { $_.due -and $_.due -lt $today } | Sort-Object due)
$facts.work_plan = [ordered]@{
    scope = 'Planner tasks assigned to the core IT Operations team'
    completed_in_month = $doneM.Count
    completed_by_person = $byPerson
    completed_examples = @($doneM | Select-Object -Last 15 | ForEach-Object { [ordered]@{ task = $_.title; who = $_.who; completed = D $_.completed } })
    created_in_month = @($tasks | Where-Object { $_.created -and $_.created -ge $mStart -and $_.created -lt $mEnd }).Count
    open_now = $open.Count
    in_progress_now = @($open | Where-Object { $_.status -eq 'In progress' }).Count
    blocked_now = @($open | Where-Object { $_.bucket -like 'Blocked*' } | ForEach-Object { [ordered]@{ task = $_.title; who = $_.who; due = D $_.due } })
    overdue_now_count = $overdue.Count
    overdue_now = @($overdue | Select-Object -First 15 | ForEach-Object { [ordered]@{ task = $_.title; who = $_.who; due = D $_.due; days_overdue = [int]($today - $_.due).TotalDays } })
    due_next_month_count = @($open | Where-Object { $_.due -and $_.due -ge $next -and $_.due -lt $nextEnd }).Count
    due_next_month = @($open | Where-Object { $_.due -and $_.due -ge $next -and $_.due -lt $nextEnd } | Sort-Object due | Select-Object -First 20 | ForEach-Object { [ordered]@{ task = $_.title; who = $_.who; due = D $_.due } })
}

# Capacity: "By quarter" block, "<quarter> planned" / "<quarter> available" pairs
$g = $sh['Capacity']; $cap = @()
if ($g) {
    $startRow = $g.Keys | Sort-Object | Where-Object { (To-Text (Get-Cell $g $_ 1)) -like 'By quarter*' } | Select-Object -First 1
    if ($startRow) {
        $hdr = $g[$startRow + 1]; $r = $startRow + 2
        while ($g.ContainsKey($r)) {
            $person = To-Text (Get-Cell $g $r 1)
            if (-not $person -or $person -eq 'Total' -or -not ((Get-Cell $g $r 2) -is [double])) { break }
            foreach ($c in ($hdr.Keys | Sort-Object)) {
                $h = To-Text $hdr[$c]
                if ($h -like '* planned') { $p = Get-Cell $g $r $c; $a = Get-Cell $g $r ($c + 1); if ($a) { $cap += [pscustomobject]@{ person = $person; quarter = $h -replace ' planned$', ''; planned = [math]::Round($p, 1); available = [math]::Round($a, 1); pct = [int][math]::Round(100 * $p / $a) } } }
            }
            $r++
        }
    }
}
$curQ = '{0} Q{1}' -f $next.Year, [math]::Ceiling($next.Month / 3)
$capQ = @($cap | Where-Object { $_.quarter -eq $curQ }); if (-not $capQ) { $capQ = @($cap | Where-Object { $_.quarter -eq ($cap | Select-Object -First 1).quarter }) }
$facts.capacity = [ordered]@{ quarter = $(if ($capQ) { $capQ[0].quarter } else { $null }); note = 'planned days of work as % of available days; over 100% = over-committed'
                              people = @($capQ | Sort-Object pct -Descending | ForEach-Object { [ordered]@{ person = $_.person; planned_days = $_.planned; available_days = $_.available; utilisation_pct = $_.pct } }) }

# Change requests
$g = $sh['Changes import']
$cc = Get-Columns $g 1 @('Change', 'Subject', 'Status', 'Closed', 'Agent', 'Planned start', 'Created', 'Closed date') 'Changes import'
$chg = @(foreach ($r in ($g.Keys | Where-Object { $_ -gt 1 })) {
    $ref = To-Text (Get-Cell $g $r $cc['Change']); if ($ref -notmatch '^CHN-') { continue }
    [pscustomobject]@{ ref = $ref; subject = To-Text (Get-Cell $g $r $cc['Subject']); status = To-Text (Get-Cell $g $r $cc['Status'])
                       closed = (To-Text (Get-Cell $g $r $cc['Closed'])) -match '^(Yes|True)$'; agent = To-Text (Get-Cell $g $r $cc['Agent'])
                       start = To-Date (Get-Cell $g $r $cc['Planned start']); created = To-Date (Get-Cell $g $r $cc['Created']); closedOn = To-Date (Get-Cell $g $r $cc['Closed date']) }
})
$facts.change_requests = [ordered]@{
    raised_in_month = @($chg | Where-Object { $_.created -and $_.created -ge $mStart -and $_.created -lt $mEnd }).Count
    closed_in_month = @($chg | Where-Object { $_.closedOn -and $_.closedOn -ge $mStart -and $_.closedOn -lt $mEnd }).Count
    open_now = @($chg | Where-Object { -not $_.closed }).Count
    open_start_date_passed_not_started = @($chg | Where-Object { -not $_.closed -and $_.status -eq 'Open' -and $_.start -and $_.start -lt $today }).Count
    planned_next_month = @($chg | Where-Object { -not $_.closed -and $_.start -and $_.start -ge $next -and $_.start -lt $nextEnd } | Sort-Object start | Select-Object -First 15 | ForEach-Object { [ordered]@{ change = $_.ref; subject = $_.subject; who = $_.agent; start = D $_.start } })
}

# ------------------------------------------------------------------ maintenance calendar (optional)
if ($MaintenancePath -and (Test-Path -LiteralPath $MaintenancePath)) {
    try {
        $g = (Read-XlsxSheets $MaintenancePath @('Calendar'))['Calendar']
        $mc = Get-Columns $g 1 @('Ref', 'Title', 'System', 'Start', 'End', 'Service impact', 'Owner', 'Status') 'Calendar'
        $facts.maintenance_next_month = @(foreach ($r in ($g.Keys | Where-Object { $_ -gt 1 } | Sort-Object)) {
            $s = To-Date (Get-Cell $g $r $mc['Start']); $e = To-Date (Get-Cell $g $r $mc['End']); if (-not $e) { $e = $s }
            if (-not $s -or $s -ge $nextEnd -or $e -lt $next) { continue }
            [ordered]@{ ref = To-Text (Get-Cell $g $r $mc['Ref']); title = To-Text (Get-Cell $g $r $mc['Title']); system = To-Text (Get-Cell $g $r $mc['System'])
                        start = D $s; end = D $e; impact = To-Text (Get-Cell $g $r $mc['Service impact']); owner = To-Text (Get-Cell $g $r $mc['Owner']); status = To-Text (Get-Cell $g $r $mc['Status']) }
        })
        $facts.maintenance_calendar_saved = (Get-Item -LiteralPath $MaintenancePath).LastWriteTime.ToString('s')
    } catch { $facts.notes += "Maintenance calendar not read: $($_.Exception.Message)" }
} else { $facts.notes += 'Maintenance calendar not found - not included.' }

# ------------------------------------------------------------------ Freshservice (read-only)
$hd = [ordered]@{ ok = $false }
if (-not $NoFreshservice) {
    try {
        $keyStore = Join-Path $env:APPDATA 'CABI\freshservice-agenda.key'
        $apiKey = if ($env:FRESHSERVICE_API_KEY) { $env:FRESHSERVICE_API_KEY }
               elseif (Test-Path $keyStore) { $s = Get-Content $keyStore | ConvertTo-SecureString; [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
               elseif (Test-Path -LiteralPath $ApiKeyPath) { Get-Content -LiteralPath $ApiKeyPath | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9]{16,}$' } | Select-Object -First 1 }
        if (-not $apiKey) { throw 'no API key' }
        $hdr = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${apiKey}:X")) }
        $count = {
            param($q)
            $u = "https://$FreshserviceDomain/api/v2/tickets/filter?query=" + [uri]::EscapeDataString('"' + $q + '"') + "&workspace_id=$Workspace"
            $res = Invoke-RestMethod -Uri $u -Headers $hdr -TimeoutSec 60 -UseBasicParsing
            if ($null -ne $res.total) { [int]$res.total } else { @($res.tickets).Count }
        }
        $f = $mStart.ToString('yyyy-MM-dd', $inv); $t = $mEnd.ToString('yyyy-MM-dd', $inv); $now = $today.ToString('yyyy-MM-dd', $inv)
        $hd.raised_in_month = & $count "created_at:>'$f' AND created_at:<'$t'"
        $hd.resolved_or_closed_in_month = & $count "(status:4 OR status:5) AND updated_at:>'$f' AND updated_at:<'$t'"
        $hd.resolved_note = 'approximate: tickets now Resolved/Closed whose last update fell in the month'
        $hd.open_now = & $count "status:2 OR status:3"
        $hd.open_past_due_now = & $count "(status:2 OR status:3) AND due_by:<'$now'"
        $hd.ok = $true
    } catch { $hd.error = $_.Exception.Message; $facts.notes += "Freshservice not read: $($_.Exception.Message)" }
}
$facts.helpdesk = $hd

$out = Join-Path $OutFolder "facts-$monthKey.json"
[IO.File]::WriteAllText($out, ($facts | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
Write-Host "Facts for $($facts.month_summarised) written to $out" -ForegroundColor Green
