<#
.SYNOPSIS
    Builds the agenda for the weekly IT Operations team meeting (Word document) from Planner and Freshservice.

.DESCRIPTION
    For the core team (Steve Evans, Shawn Steele, Jamie Brown, Kieran Duffy, Manu Sharma, Ed Robinson) it:
      1. reads the work plan workbook (last SAVED version) - the 'Planner import' and 'Changes import' tabs that the
         7pm Azure Automation job refreshes, plus 'Work plan' for task owners. Nothing in the workbook is changed.
      2. reads each engineer's open helpdesk tickets from Freshservice (read-only API calls, IT workspace).
      3. carries over the open actions from the previous agenda's action log.
      4. fills 'OPs team meeting agenda template.docx' and saves
         ...\Team Meetings\<year>\OPs Team Meetings\OPs team meeting agenda <meeting date>.docx

    No Excel, Word or modules needed. Windows PowerShell 5.1 or PowerShell 7.

.PARAMETER MeetingDate
    Defaults to the next Friday after today.

.PARAMETER Install
    Registers a Windows scheduled task (Thursdays 13:30 by default) that runs this script. Run once.

.PARAMETER SaveApiKey
    Stores your Freshservice API key encrypted for your Windows account (DPAPI) so the plain-text key file is not needed.

.EXAMPLE
    .\New-OpsTeamAgenda.ps1                      # agenda for the next Friday
.EXAMPLE
    .\New-OpsTeamAgenda.ps1 -MeetingDate 2026-11-20 -Force
.EXAMPLE
    .\New-OpsTeamAgenda.ps1 -Install             # every Thursday 13:30
#>
[CmdletBinding()]
param(
    [datetime] $MeetingDate,
    [DayOfWeek] $MeetingDay = 'Friday',
    [string] $MeetingTime = '09:30 to 10:30',
    [string] $Location = 'Microsoft Teams',
    [string] $Chair = 'Steve Evans',
    [string] $Cio = 'Chris Parker',
    [string] $CioTitle = '',
    [string] $Minutes = 'To be confirmed',
    [string] $TeamMeetingsFolder = (Join-Path $env:USERPROFILE 'OneDrive - CABI\Documents - Systems Engineering\Team Planning\Team Meetings'),
    [string] $WorkbookPath = (Join-Path $env:USERPROFILE 'OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx'),
    [string] $TemplatePath,
    [string] $OutFolder,                         # default: <TeamMeetingsFolder>\<meeting year>\OPs Team Meetings
    [string] $FreshserviceDomain = 'cabinternational.freshservice.com',
    [string] $FreshserviceBaseUrl,               # testing only; default https://<FreshserviceDomain>
    [int]    $Workspace = 4,                     # IT workspace (same as the Grafana collector)
    [string] $ApiKeyPath = (Join-Path $env:USERPROFILE '.cabi-secrets\freshservice-key.txt'),
    [int]    $MaxTicketsPerEngineer = 15,
    [string] $PlannerTaskUrl = 'https://tasks.office.com/cabi.org/Home/Task/{0}',
    [switch] $NoFreshservice,
    [switch] $Force,                             # overwrite an agenda that already exists for that date
    [switch] $SaveApiKey,
    [switch] $Install,
    [DayOfWeek] $InstallDay = 'Thursday',
    [string] $InstallTime = '13:30'
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------ the team (order = order in the agenda)
# Planner = the name(s) used in Planner / the workbook; Email = Freshservice agent login
$Team = @(
    [pscustomobject]@{ Name = 'Steve Evans';  Short = 'Steve';  Planner = @('Steve Evans');                    Email = 's.evans@cabi.org' }
    [pscustomobject]@{ Name = 'Shawn Steele'; Short = 'Shawn';  Planner = @('Shawn Steele');                   Email = 's.steele@cabi.org' }
    [pscustomobject]@{ Name = 'Jamie Brown';  Short = 'Jamie';  Planner = @('Jamie Brown');                    Email = 'j.brown@cabi.org' }
    [pscustomobject]@{ Name = 'Kieran Duffy'; Short = 'Kieran'; Planner = @('Kieran Duffy');                   Email = 'k.duffy@cabi.org' }
    [pscustomobject]@{ Name = 'Manu Sharma';  Short = 'Manu';   Planner = @('Manu Sharma');                    Email = 'm.sharma@cabi.org' }
    [pscustomobject]@{ Name = 'Ed Robinson';  Short = 'Ed';     Planner = @('Edward Robinson', 'Ed Robinson'); Email = 'e.robinson@cabi.org' }
)
$KeyStore = Join-Path $env:APPDATA 'CABI\freshservice-agenda.key'

# ------------------------------------------------------------------ one-off actions
if ($SaveApiKey) {
    $sec = Read-Host 'Freshservice API key (Profile settings > Your API key)' -AsSecureString
    New-Item -ItemType Directory -Force -Path (Split-Path $KeyStore) | Out-Null
    $sec | ConvertFrom-SecureString | Set-Content -Path $KeyStore -Encoding ASCII
    Write-Host "Saved, encrypted for $env:USERNAME on this PC: $KeyStore" -ForegroundColor Green
    return
}
if ($Install) {
    $script = $MyInvocation.MyCommand.Path
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`"" -WorkingDirectory (Split-Path $script)
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $InstallDay -At ([datetime]::ParseExact($InstallTime, 'HH:mm', $inv))
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive
    Register-ScheduledTask -TaskName 'CABI - OPs team meeting agenda' -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
        -Description 'Builds the IT Operations team meeting agenda (New-OpsTeamAgenda.ps1)' -Force | Out-Null
    Write-Host "Scheduled: every $InstallDay at $InstallTime (runs when you are logged on; catches up if the PC was off)." -ForegroundColor Green
    Write-Host "Test now: Start-ScheduledTask -TaskName 'CABI - OPs team meeting agenda'"
    return
}

$logDir = Join-Path $env:LOCALAPPDATA 'CABI'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
try { Start-Transcript -Path (Join-Path $logDir 'ops-team-agenda.log') -Force | Out-Null } catch { }

# ------------------------------------------------------------------ dates and paths
$today = (Get-Date).Date
if (-not $MeetingDate) {
    $MeetingDate = $today.AddDays(1)
    while ($MeetingDate.DayOfWeek -ne $MeetingDay) { $MeetingDate = $MeetingDate.AddDays(1) }
}
$MeetingDate = $MeetingDate.Date
$nextMeeting = $MeetingDate.AddDays(7)
if (-not $TemplatePath) { $TemplatePath = Join-Path $TeamMeetingsFolder 'Templates\OPs team meeting agenda template.docx' }
if (-not $OutFolder)    { $OutFolder = Join-Path $TeamMeetingsFolder ('{0}\OPs Team Meetings' -f $MeetingDate.Year) }
foreach ($p in $TemplatePath, $WorkbookPath) { if (-not (Test-Path -LiteralPath $p)) { throw "Not found: $p" } }
New-Item -ItemType Directory -Force -Path $OutFolder | Out-Null
$outFile = Join-Path $OutFolder ('OPs team meeting agenda {0}.docx' -f $MeetingDate.ToString('yyyy-MM-dd', $inv))
if ((Test-Path -LiteralPath $outFile) -and -not $Force) {
    Write-Host "Already exists (use -Force to rebuild it): $outFile" -ForegroundColor Yellow
    try { Stop-Transcript | Out-Null } catch { }
    return
}

function Fmt-Day($d)  { if ($d) { $d.ToString('d MMM yyyy', $inv) } else { '' } }
function Fmt-Short($d) { if ($d) { $d.ToString('d MMM', $inv) } else { '' } }
function Fmt-Long($d) { $d.ToString('dddd d MMMM yyyy', $inv) }

# ------------------------------------------------------------------ minimal .xlsx reader (cached values; same as Publish-WorkPlan.ps1)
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
        $wb = & $readXml 'xl/workbook.xml'; $rels = & $readXml 'xl/_rels/workbook.xml.rels'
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
            $name = $s.GetAttribute('name'); if ($Names -notcontains $name) { continue }
            $t = $relTarget[$s.GetAttribute('id', $rNs)]
            $entry = if ($t.StartsWith('/')) { $t.TrimStart('/') } else { 'xl/' + $t }
            $sheet = & $readXml $entry
            $grid = @{}
            foreach ($row in $sheet.SelectNodes("//*[local-name()='sheetData']/*[local-name()='row']")) {
                $rn = [int]$row.GetAttribute('r'); $cells = @{}; $auto = 0
                foreach ($c in $row.ChildNodes) {
                    if ($c.LocalName -ne 'c') { continue }
                    $ref = $c.GetAttribute('r')
                    if ($ref) { $letters = ($ref -replace '\d', '').ToUpper(); $col = 0; foreach ($ch in $letters.ToCharArray()) { $col = $col * 26 + ([int]$ch - 64) } }
                    else { $col = $auto + 1 }
                    $auto = $col
                    $type = $c.GetAttribute('t'); $vNode = $c.SelectSingleNode("*[local-name()='v']")
                    $v = if ($vNode) { $vNode.InnerText } else { $null }
                    $val = switch ($type) {
                        's' { if ($null -ne $v) { $shared[[int]$v] } }
                        'str' { $v }
                        'inlineStr' { (($c.SelectNodes(".//*[local-name()='t']") | ForEach-Object { $_.InnerText }) -join '') }
                        'b' { $v -eq '1' }
                        'e' { $null }
                        default { if ($null -ne $v -and $v -ne '') { [double]::Parse($v, $inv) } }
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
function Get-Cell($grid, [int]$r, [int]$c) { if ($c -gt 0 -and $grid.ContainsKey($r) -and $grid[$r].ContainsKey($c)) { $grid[$r][$c] } }
function To-Text($v) { if ($null -eq $v) { '' } else { "$v".Trim() } }
function To-Date($v) {
    if ($null -eq $v -or "$v" -eq '') { return $null }
    if ($v -is [double]) { if ($v -gt 20000 -and $v -lt 80000) { return [datetime]::FromOADate($v).Date } else { return $null } }
    $d = [datetime]::MinValue
    foreach ($f in 'yyyy-MM-dd', 'dd/MM/yyyy', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-dd HH:mm:ss') { if ([datetime]::TryParseExact("$v".Trim(), $f, $inv, 'None', [ref]$d)) { return $d.Date } }
    return $null
}
# header row -> @{ name = column }
function Get-Columns($grid, [int]$headerRow, [string[]]$required, [string]$tab) {
    $map = @{}
    if ($grid.ContainsKey($headerRow)) { foreach ($c in $grid[$headerRow].Keys) { $map[(To-Text $grid[$headerRow][$c])] = $c } }
    $miss = @($required | Where-Object { -not $map.ContainsKey($_) })
    if ($miss) { throw "The '$tab' tab has no column(s) $($miss -join ', ') in row $headerRow - has the layout changed?" }
    $map
}

# ------------------------------------------------------------------ read the workbook
$wbInfo = Get-Item -LiteralPath $WorkbookPath
Write-Host "Workbook: $WorkbookPath (saved $($wbInfo.LastWriteTime.ToString('ddd dd MMM HH:mm', $inv)))" -ForegroundColor Cyan
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('agenda-' + [guid]::NewGuid().ToString('N') + '.xlsx')
Copy-Item -LiteralPath $WorkbookPath -Destination $tmp
try { $sheets = Read-XlsxSheets $tmp @('Planner import', 'Work plan', 'Changes import') } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
foreach ($n in 'Planner import', 'Changes import') { if (-not $sheets.ContainsKey($n)) { throw "Workbook has no '$n' tab." } }

# name -> team member
$who = @{}; foreach ($m in $Team) { foreach ($n in $m.Planner + $m.Name) { $who[$n.ToLower()] = $m } }
function Get-Member([string]$n) { if ($n -and $who.ContainsKey($n.Trim().ToLower())) { $who[$n.Trim().ToLower()] } }
function Is-Person([string]$n) { $n -and $n -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-' }

# Work plan owners (W-number -> owner) so a shared task is listed under its lead
$wpOwner = @{}
if ($sheets.ContainsKey('Work plan')) {
    $g = $sheets['Work plan']; $cols = Get-Columns $g 4 @('ID', 'Owner') 'Work plan'
    foreach ($r in $g.Keys) { if ($r -gt 4) { $id = To-Text (Get-Cell $g $r $cols['ID']); if ($id -match '^W\d{3,4}$') { $wpOwner[$id] = To-Text (Get-Cell $g $r $cols['Owner']) } } }
}

# Changes (Freshservice change requests, refreshed into the workbook nightly)
$g = $sheets['Changes import']
$cc = Get-Columns $g 1 @('Change', 'W', 'Subject', 'Status', 'Closed', 'Agent', 'Planned start', 'Planned end', 'Link') 'Changes import'
$changes = @(foreach ($r in ($g.Keys | Where-Object { $_ -gt 1 } | Sort-Object)) {
    $ref = To-Text (Get-Cell $g $r $cc['Change']); if ($ref -notmatch '^CHN-\d+') { continue }
    [pscustomobject]@{
        ref = $ref; w = To-Text (Get-Cell $g $r $cc['W']); subject = To-Text (Get-Cell $g $r $cc['Subject']); status = To-Text (Get-Cell $g $r $cc['Status'])
        closed = (To-Text (Get-Cell $g $r $cc['Closed'])) -match '^(Yes|True)$'; agent = To-Text (Get-Cell $g $r $cc['Agent'])
        start = To-Date (Get-Cell $g $r $cc['Planned start']); end = To-Date (Get-Cell $g $r $cc['Planned end']); link = To-Text (Get-Cell $g $r $cc['Link'])
    }
})
$openChanges = @($changes | Where-Object { -not $_.closed })
$changeByW = @{}
foreach ($c in ($openChanges | Sort-Object { if ($_.start) { $_.start } else { [datetime]::MaxValue } })) { if ($c.w -and -not $changeByW.ContainsKey($c.w)) { $changeByW[$c.w] = $c } }

# Planner tasks
$g = $sheets['Planner import']
$pc = Get-Columns $g 1 @('Task ID', 'Task Name', 'Bucket', 'Status', 'Assigned To', 'Start date', 'Due date', 'Completed Date') 'Planner import'
$tasks = @(foreach ($r in ($g.Keys | Where-Object { $_ -gt 1 } | Sort-Object)) {
    $title = To-Text (Get-Cell $g $r $pc['Task Name']); if (-not $title) { continue }
    $bucket = To-Text (Get-Cell $g $r $pc['Bucket']); if ($bucket -eq 'Documents') { continue }
    $assigned = @((To-Text (Get-Cell $g $r $pc['Assigned To'])) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { Is-Person $_ })
    $members = @($assigned | ForEach-Object { Get-Member $_ } | Where-Object { $_ } | Select-Object -Unique)
    $wid = if ($title -match '^(W\d{3,4})\b') { $Matches[1] } else { '' }
    $lead = $null
    if ($wid -and $wpOwner.ContainsKey($wid)) { $lead = Get-Member $wpOwner[$wid] }
    if (-not $lead -and $members.Count) { $lead = $members[0] }
    if (-not $lead) { continue }                                   # not a core-team task
    if ($members -notcontains $lead) { $members = @($lead) + $members }
    $status = To-Text (Get-Cell $g $r $pc['Status'])
    $done = $status -eq 'Completed'
    $due = To-Date (Get-Cell $g $r $pc['Due date']); $start = To-Date (Get-Cell $g $r $pc['Start date'])
    $completed = To-Date (Get-Cell $g $r $pc['Completed Date'])
    $blocked = (-not $done) -and $bucket -like 'Blocked*'
    $others = @($assigned | Where-Object { $m = Get-Member $_; -not $m -or $m.Name -ne $lead.Name } | ForEach-Object { $m = Get-Member $_; if ($m) { $m.Name } else { $_ } } | Select-Object -Unique)
    $t = [pscustomobject]@{
        id = To-Text (Get-Cell $g $r $pc['Task ID']); wid = $wid; title = $title; bucket = $bucket; status = $status
        lead = $lead; members = $members; others = $others; start = $start; due = $due; completed = $completed; done = $done
        blocked = $blocked; inprog = (-not $done) -and (-not $blocked) -and $status -eq 'In progress'
        overdue = (-not $done) -and $due -and $due -lt $today
        due14 = (-not $done) -and $due -and $due -ge $today -and $due -le $today.AddDays(14)
        due7 = (-not $done) -and $due -and $due -ge $today -and $due -le $today.AddDays(7)
        closed7 = $done -and $completed -and $completed -gt $today.AddDays(-7)
        closed30 = $done -and $completed -and $completed -gt $today.AddDays(-30)
        starting = (-not $done) -and $status -eq 'Not started' -and $start -and $start -le $today.AddDays(14)
        change = $(if ($wid -and $changeByW.ContainsKey($wid)) { $changeByW[$wid] } else { $null })
        url = ''
    }
    if ($t.id -match '^[A-Za-z0-9_-]{20,}$') { $t.url = $PlannerTaskUrl -f [uri]::EscapeDataString($t.id) }
    $t | Add-Member -NotePropertyName discuss -NotePropertyValue ($t.blocked -or $t.overdue -or $t.due7)
    $t
})
if ($tasks.Count -lt 10) { throw "Only $($tasks.Count) team tasks found in 'Planner import' - check the workbook." }
Write-Host "Planner: $($tasks.Count) team tasks; changes: $($openChanges.Count) open"

# ------------------------------------------------------------------ Freshservice: open tickets per engineer
$fs = [ordered]@{ ok = $false; note = ''; tickets = @{}; statusName = @{} }
foreach ($m in $Team) { $fs.tickets[$m.Name] = @() }
function Get-ApiKey {
    if ($env:FRESHSERVICE_API_KEY) { return $env:FRESHSERVICE_API_KEY.Trim() }
    if (Test-Path -LiteralPath $KeyStore) {
        $sec = Get-Content -LiteralPath $KeyStore | ConvertTo-SecureString
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    if ($ApiKeyPath -and (Test-Path -LiteralPath $ApiKeyPath)) {
        $k = Get-Content -LiteralPath $ApiKeyPath | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9]{16,}$' } | Select-Object -First 1
        if ($k) { return $k }
    }
    $null
}
if (-not $NoFreshservice) {
    try {
        $key = Get-ApiKey
        if (-not $key) { throw "no API key (run .\New-OpsTeamAgenda.ps1 -SaveApiKey)" }
        $base = if ($FreshserviceBaseUrl) { $FreshserviceBaseUrl.TrimEnd('/') } else { "https://$FreshserviceDomain" }
        $hdr = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${key}:X")) }
        $fsGet = {
            param($path)
            for ($try = 1; ; $try++) {
                try { return Invoke-RestMethod -Uri ($base + $path) -Headers $hdr -Method Get -TimeoutSec 60 -UseBasicParsing }
                catch {
                    $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                    if ($code -eq 429 -and $try -lt 4) { Start-Sleep -Seconds (20 * $try); continue }
                    throw
                }
            }
        }
        # statuses: everything except Resolved/Closed counts as open
        $openIds = @(2, 3); $fs.statusName = @{ 2 = 'Open'; 3 = 'Pending'; 4 = 'Resolved'; 5 = 'Closed' }
        try {
            $ff = & $fsGet "/api/v2/ticket_form_fields?workspace_id=$Workspace"
            $st = @($ff.ticket_fields | Where-Object { $_.name -eq 'status' } | Select-Object -First 1)
            if ($st -and $st[0].choices) {
                $names = @{}
                foreach ($ch in $st[0].choices) {
                    if ($null -ne $ch.id) { $names[[int]$ch.id] = "$($ch.value)" }
                }
                if ($names.Count) { $fs.statusName = $names; $openIds = @($names.Keys | Where-Object { $names[$_] -notmatch '^(Resolved|Closed)$' } | Sort-Object) }
            }
        } catch { Write-Warning "Freshservice status list not read ($($_.Exception.Message)) - using Open and Pending only." }
        $statusQuery = '(' + (($openIds | ForEach-Object { "status:$_" }) -join ' OR ') + ')'
        $total = 0
        foreach ($m in $Team) {
            $ag = & $fsGet ("/api/v2/agents?email=" + [uri]::EscapeDataString($m.Email))
            $agent = @($ag.agents) | Select-Object -First 1
            if (-not $agent) { Write-Warning "No Freshservice agent for $($m.Email)"; continue }
            $q = [uri]::EscapeDataString('"' + "agent_id:$($agent.id) AND $statusQuery" + '"')
            $list = @()
            for ($page = 1; $page -le 10; $page++) {
                $res = & $fsGet "/api/v2/tickets/filter?query=$q&page=$page&workspace_id=$Workspace"
                $batch = @($res.tickets); $list += $batch
                if ($batch.Count -lt 30) { break }
            }
            $fs.tickets[$m.Name] = @($list | ForEach-Object {
                $created = if ($_.created_at) { ([datetime]$_.created_at).ToLocalTime() } else { $null }
                $dueBy = if ($_.due_by) { ([datetime]$_.due_by).ToLocalTime() } else { $null }
                $updated = if ($_.updated_at) { ([datetime]$_.updated_at).ToLocalTime() } else { $null }
                [pscustomobject]@{ id = [int64]$_.id; subject = "$($_.subject)"; status = [int]$_.status; priority = [int]$_.priority
                                   created = $created; due = $dueBy; updated = $updated; type = "$($_.type)" }
            })
            $total += $list.Count
        }
        $fs.ok = $true
        Write-Host "Freshservice: $total open tickets for the team"
    } catch {
        $fs.note = "Freshservice was not reached when this agenda was prepared ($($_.Exception.Message)). Check open tickets in Freshservice or Grafana (Freshservice dashboard)."
        Write-Warning $fs.note
    }
} else { $fs.note = 'Freshservice not read for this agenda (-NoFreshservice).' }
$PRIO = @{ 1 = 'Low'; 2 = 'Medium'; 3 = 'High'; 4 = 'Urgent' }
$now = Get-Date

# ------------------------------------------------------------------ Word XML helpers (styles match the existing Ops agenda)
$script:links = New-Object 'System.Collections.Generic.List[object]'
function X([string]$s) { [Security.SecurityElement]::Escape($s) }
function Add-Link([string]$url) { $id = 'rIdAg' + ($script:links.Count + 1); $script:links.Add(@($id, $url)); $id }
function Run([string]$text, [switch]$Bold, [switch]$Italic, [string]$Color, [int]$Size = 20) {
    $rp = '<w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:cs="Arial"/>' + $(if ($Bold) { '<w:b/>' }) + $(if ($Italic) { '<w:i/>' }) + $(if ($Color) { "<w:color w:val=`"$Color`"/>" }) + "<w:sz w:val=`"$Size`"/>"
    "<w:r><w:rPr>$rp</w:rPr><w:t xml:space=`"preserve`">$(X $text)</w:t></w:r>"
}
function LinkRun([string]$text, [string]$url, [int]$Size = 18) {
    if (-not $url) { return (Run $text -Size $Size) }
    $id = Add-Link $url
    "<w:hyperlink r:id=`"$id`"><w:r><w:rPr><w:rFonts w:ascii=`"Arial`" w:hAnsi=`"Arial`"/><w:color w:val=`"2F6FA8`"/><w:u w:val=`"single`"/><w:sz w:val=`"$Size`"/></w:rPr><w:t xml:space=`"preserve`">$(X $text)</w:t></w:r></w:hyperlink>"
}
function Para([string]$runs, [int]$Before = 0, [int]$After = 120, [switch]$KeepNext) {
    "<w:p><w:pPr>$(if ($KeepNext) { '<w:keepNext/>' })<w:spacing w:before=`"$Before`" w:after=`"$After`"/></w:pPr>$runs</w:p>"
}
function Text([string]$s) { Para (Run $s) }
function Note([string]$s) { Para (Run $s -Italic -Color '56656F' -Size 18) -Before 60 -After 160 }
function SubHead([string]$name, [string]$line) {
    (Para (Run $name -Bold -Color '13232E' -Size 22) -Before 200 -After 40 -KeepNext) + $(if ($line) { Para (Run $line -Color '56656F' -Size 18) -After 80 -KeepNext })
}
# cells: string, or hashtable @{ t = text; url = link; fill = hex; bold = $true }
function Table([int[]]$widths, [string[]]$headers, $rows) {
    $w = ($widths | Measure-Object -Sum).Sum
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("<w:tbl><w:tblPr><w:tblW w:w=`"$w`" w:type=`"dxa`"/><w:tblLayout w:type=`"fixed`"/><w:tblBorders><w:top w:val=`"single`" w:color=`"C9D3D6`" w:sz=`"4`"/><w:bottom w:val=`"single`" w:color=`"C9D3D6`" w:sz=`"4`"/><w:insideH w:val=`"single`" w:color=`"C9D3D6`" w:sz=`"4`"/></w:tblBorders><w:tblCellMar><w:top w:w=`"50`" w:type=`"dxa`"/><w:left w:w=`"90`" w:type=`"dxa`"/><w:bottom w:w=`"50`" w:type=`"dxa`"/><w:right w:w=`"90`" w:type=`"dxa`"/></w:tblCellMar></w:tblPr><w:tblGrid>")
    foreach ($x in $widths) { [void]$sb.Append("<w:gridCol w:w=`"$x`"/>") }
    [void]$sb.Append('</w:tblGrid><w:tr><w:trPr><w:tblHeader/></w:trPr>')
    for ($i = 0; $i -lt $headers.Count; $i++) {
        [void]$sb.Append("<w:tc><w:tcPr><w:tcW w:w=`"$($widths[$i])`" w:type=`"dxa`"/><w:shd w:val=`"clear`" w:color=`"auto`" w:fill=`"13232E`"/><w:vAlign w:val=`"center`"/></w:tcPr><w:p><w:pPr><w:spacing w:before=`"0`" w:after=`"0`"/></w:pPr>$(Run $headers[$i] -Bold -Color 'FFFFFF' -Size 18)</w:p></w:tc>")
    }
    [void]$sb.Append('</w:tr>')
    foreach ($row in $rows) {
        [void]$sb.Append('<w:tr><w:trPr><w:cantSplit/></w:trPr>')
        for ($i = 0; $i -lt $headers.Count; $i++) {
            $c = $row[$i]; if ($c -isnot [hashtable]) { $c = @{ t = "$c" } }
            $shd = if ($c.fill) { "<w:shd w:val=`"clear`" w:color=`"auto`" w:fill=`"$($c.fill)`"/>" } else { '' }
            $runs = if ($c.url) { LinkRun "$($c.t)" $c.url } elseif ($c.bold) { Run "$($c.t)" -Bold -Size 18 } else { Run "$($c.t)" -Size 18 }
            [void]$sb.Append("<w:tc><w:tcPr><w:tcW w:w=`"$($widths[$i])`" w:type=`"dxa`"/>$shd<w:vAlign w:val=`"center`"/></w:tcPr><w:p><w:pPr><w:spacing w:before=`"0`" w:after=`"0`"/></w:pPr>$runs</w:p></w:tc>")
        }
        [void]$sb.Append('</w:tr>')
    }
    [void]$sb.Append('</w:tbl>')
    $sb.ToString() + (Para '' -After 60)
}
$RED = 'F8D7DA'; $AMBER = 'FFF2CC'; $GREEN = 'E2F0D9'; $BLUE = 'DCE8F5'
function TaskCell($t) { @{ t = $(if ($t.title.Length -gt 70) { $t.title.Substring(0, 67) + '...' } else { $t.title }); url = $t.url } }
function ChangeCell($t) { if ($t.change) { @{ t = "$($t.change.ref) $($t.change.status)"; url = $t.change.link } } else { '' } }
function Window($c) { if ($c -and $c.start) { if ($c.end -and $c.end -ne $c.start) { "$(Fmt-Short $c.start) to $(Fmt-Short $c.end)" } else { Fmt-Short $c.start } } else { '' } }
function Plural([int]$n, [string]$one, [string]$many) { if ($n -eq 1) { "$n $one" } else { "$n $many" } }

# ------------------------------------------------------------------ block: previous actions
function Get-PreviousActions {
    $folders = @($OutFolder, (Join-Path $TeamMeetingsFolder ('{0}\OPs Team Meetings' -f ($MeetingDate.Year - 1)))) | Where-Object { Test-Path -LiteralPath $_ }
    $prev = $folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter 'OPs team meeting agenda *.docx' } |
        Where-Object { $_.BaseName -match '(\d{4}-\d{2}-\d{2})$' -and [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd', $inv) -lt $MeetingDate } |
        Sort-Object Name -Descending | Select-Object -First 1
    if (-not $prev) { return @{ file = $null; rows = @() } }
    $tmpDoc = Join-Path ([IO.Path]::GetTempPath()) ('prev-' + [guid]::NewGuid().ToString('N') + '.docx')
    Copy-Item -LiteralPath $prev.FullName -Destination $tmpDoc
    $rows = @()
    try {
        $zip = [IO.Compression.ZipFile]::OpenRead($tmpDoc)
        try { $sr = New-Object IO.StreamReader($zip.GetEntry('word/document.xml').Open()); $xml = New-Object Xml.XmlDocument; $xml.LoadXml($sr.ReadToEnd()); $sr.Dispose() } finally { $zip.Dispose() }
        foreach ($tbl in $xml.SelectNodes("//*[local-name()='tbl']")) {
            $trs = @($tbl.SelectNodes("*[local-name()='tr']"))
            if (-not $trs.Count) { continue }
            $hdr = @($trs[0].SelectNodes("*[local-name()='tc']") | ForEach-Object { $_.InnerText.Trim() })
            if (($hdr -join '|') -notmatch '^No\.\|Action\|Owner\|Due') { continue }
            foreach ($tr in ($trs | Select-Object -Skip 1)) {
                $c = @($tr.SelectNodes("*[local-name()='tc']") | ForEach-Object { $_.InnerText.Trim() })
                if ($c.Count -ge 2 -and $c[1]) { $rows += , @($c[1], $(if ($c.Count -gt 2) { $c[2] } else { '' }), $(if ($c.Count -gt 3) { $c[3] } else { '' })) }
            }
        }
    } finally { Remove-Item $tmpDoc -Force -ErrorAction SilentlyContinue }
    @{ file = $prev.Name; rows = $rows }
}
$pa = Get-PreviousActions
$blkActions = if (-not $pa.file) { Text 'No previous agenda in the OPs Team Meetings folder yet. Actions agreed at this meeting go in the action log at the end.' }
              elseif (-not $pa.rows.Count) { Text "No actions were recorded in the action log of the previous agenda ($($pa.file))." }
              else {
                  $n = 0
                  (Text "From the action log of the previous agenda ($($pa.file)). Update each one: done, still open (new date) or dropped.") +
                  (Table @(500, 4638, 1700, 1300, 1500) @('No.', 'Action', 'Owner', 'Due', 'Update') @($pa.rows | ForEach-Object { $n++; , @("$n", $_[0], $_[1], $_[2], '') }))
              }

# ------------------------------------------------------------------ block: team summary
$open = @($tasks | Where-Object { -not $_.done })
$stats = @{}
foreach ($m in $Team) {
    $mine = @($tasks | Where-Object { $_.members.Name -contains $m.Name })
    $tk = @($fs.tickets[$m.Name])
    $stats[$m.Name] = [pscustomobject]@{
        inprog = @($mine | Where-Object inprog).Count; blocked = @($mine | Where-Object blocked).Count; overdue = @($mine | Where-Object overdue).Count
        due14 = @($mine | Where-Object due14).Count; closed7 = @($mine | Where-Object closed7).Count; closed30 = @($mine | Where-Object closed30).Count
        changes = @($openChanges | Where-Object { (Get-Member $_.agent).Name -eq $m.Name }).Count
        tickets = $tk.Count; ticketsOverdue = @($tk | Where-Object { $_.due -and $_.due -lt $now }).Count
    }
}
$teamChanges = @($openChanges | Where-Object { Get-Member $_.agent })
$sumLine = 'Across the team: {0} in progress, {1} blocked, {2} overdue; {3} closed in the last 7 days; {4} open change requests' -f `
    @($tasks | Where-Object inprog).Count, @($tasks | Where-Object blocked).Count, @($tasks | Where-Object overdue).Count, @($tasks | Where-Object closed7).Count, $teamChanges.Count
if ($fs.ok) { $sumLine += '; {0} open helpdesk tickets.' -f (($Team | ForEach-Object { $stats[$_.Name].tickets } | Measure-Object -Sum).Sum) } else { $sumLine += '.' }
$sumRows = @($Team | ForEach-Object { $s = $stats[$_.Name]
    , @(@{ t = $_.Name; bold = $true }, $s.inprog, @{ t = "$($s.blocked)"; fill = $(if ($s.blocked) { $RED }) }, @{ t = "$($s.overdue)"; fill = $(if ($s.overdue) { $RED }) },
        $s.due14, $s.closed7, $s.closed30, $s.changes, $(if ($fs.ok) { @{ t = "$($s.tickets)"; fill = $(if ($s.ticketsOverdue) { $AMBER }) } } else { '-' })) })
$blkSummary = (Text $sumLine) + (Table @(1400, 1050, 950, 950, 1000, 1000, 1050, 1000, 1238) @('Engineer', 'In progress', 'Blocked', 'Overdue', 'Due in 14 days', 'Closed last 7 days', 'Closed last 30 days', 'Open changes', 'Helpdesk tickets') $sumRows) +
              (Note "Counts include shared tasks for each person assigned. In the lists below each task appears once: blocked, overdue and due this week under item 4, everything else under its lead in item 5. Helpdesk tickets: amber = some are past their due time (item 6).")

# ------------------------------------------------------------------ block: blockers, overdue, due this week
$order = { if ($_.blocked) { 0 } elseif ($_.overdue) { 1 } else { 2 } }
$disc = @($tasks | Where-Object discuss | Sort-Object $order, @{ e = { if ($_.due) { $_.due } else { [datetime]::MaxValue } } })
$blkDiscuss = if (-not $disc.Count) { Text 'Nothing blocked, overdue or due in the next seven days.' } else {
    (Text ('{0}, {1} and {2}.' -f (Plural @($disc | Where-Object blocked).Count 'blocked task' 'blocked tasks'), (Plural @($disc | Where-Object { -not $_.blocked -and $_.overdue }).Count 'overdue' 'overdue'), (Plural @($disc | Where-Object { -not $_.blocked -and -not $_.overdue }).Count 'due in the next seven days' 'due in the next seven days'))) +
    (Table @(1100, 3338, 1900, 1100, 1200, 1000) @('Issue', 'Task', 'Who', 'Due', 'Change', 'Window') @($disc | ForEach-Object {
        $issue = if ($_.blocked) { @{ t = 'Blocked'; fill = $RED } } elseif ($_.overdue) { @{ t = 'Overdue'; fill = $RED } } else { @{ t = 'Due this week'; fill = $AMBER } }
        , @($issue, (TaskCell $_), ((@($_.lead.Name) + $_.others) -join ', '), (Fmt-Day $_.due), (ChangeCell $_), (Window $_.change)) }))
}

# ------------------------------------------------------------------ block: round the table
$sbEng = New-Object Text.StringBuilder
foreach ($m in $Team) {
    $s = $stats[$m.Name]
    $line = '{0} in progress · {1} blocked · {2} overdue · {3} due in 14 days · {4} closed this week' -f $s.inprog, $s.blocked, $s.overdue, $s.due14, $s.closed7
    if ($fs.ok) { $line += ' · ' + (Plural $s.tickets 'open helpdesk ticket' 'open helpdesk tickets') }
    [void]$sbEng.Append((SubHead $m.Name $line))
    $lead = @($tasks | Where-Object { $_.lead.Name -eq $m.Name -and -not $_.discuss })
    $rows = @()
    foreach ($t in @($lead | Where-Object inprog | Sort-Object { if ($_.due) { $_.due } else { [datetime]::MaxValue } })) { $rows += , @('In progress', (TaskCell $t), (Fmt-Day $t.due), ($t.others -join ', '), (ChangeCell $t), (Window $t.change)) }
    foreach ($t in @($lead | Where-Object { $_.starting -and -not $_.inprog } | Sort-Object start)) { $rows += , @(@{ t = $(if ($t.start -lt $today) { 'Start date passed' } else { 'Starts ' + (Fmt-Short $t.start) }); fill = $BLUE }, (TaskCell $t), (Fmt-Day $t.due), ($t.others -join ', '), (ChangeCell $t), (Window $t.change)) }
    foreach ($t in @($tasks | Where-Object { $_.lead.Name -eq $m.Name -and $_.closed7 } | Sort-Object completed)) { $rows += , @(@{ t = 'Closed this week'; fill = $GREEN }, (TaskCell $t), (Fmt-Day $t.completed), ($t.others -join ', '), '', '') }
    if ($rows.Count) { [void]$sbEng.Append((Table @(1450, 3238, 1100, 1650, 1200, 1000) @('Status', 'Task', 'Due', 'Shared with', 'Change', 'Window') $rows)) }
    else { [void]$sbEng.Append((Text 'Nothing else in progress, starting in the next two weeks or closed this week.')) }
    $nDisc = @($tasks | Where-Object { $_.lead.Name -eq $m.Name -and $_.discuss }).Count
    $help = @($open | Where-Object { $_.lead.Name -ne $m.Name -and ($_.members.Name -contains $m.Name) -and ($_.inprog -or $_.discuss -or $_.starting) } |
        ForEach-Object { '{0} ({1})' -f $(if ($_.wid) { $_.wid } else { $_.title.Substring(0, [Math]::Min(30, $_.title.Length)) }), $_.lead.Short } | Select-Object -Unique)
    $tail = @()
    if ($nDisc) { $tail += (Plural $nDisc 'blocked, overdue or due item' 'blocked, overdue or due items') + ' under item 4.' }
    if ($help.Count) { $tail += 'Also helping on: ' + ($help -join ', ') + '.' }
    if ($tail.Count) { [void]$sbEng.Append((Note ($tail -join ' '))) }
}
$blkEngineers = $sbEng.ToString()

# ------------------------------------------------------------------ block: helpdesk tickets
if (-not $fs.ok) { $blkHelpdesk = Text $fs.note }
else {
    $all = @($Team | ForEach-Object { $fs.tickets[$_.Name] } | ForEach-Object { $_ })
    $over = @($all | Where-Object { $_.due -and $_.due -lt $now }).Count
    $hi = @($all | Where-Object { $_.priority -ge 3 }).Count
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append((Text ('{0} open helpdesk tickets assigned to the team: {1} past their due time, {2} urgent or high priority. Each engineer: anything stuck, anything to hand over, anything to close.' -f $all.Count, $over, $hi)))
    $hrows = @($Team | ForEach-Object {
        $tk = @($fs.tickets[$_.Name]); $o = @($tk | Where-Object { $_.due -and $_.due -lt $now }).Count
        $oldest = if ($tk.Count) { [int](($tk | Where-Object created | ForEach-Object { ($now - $_.created).TotalDays } | Measure-Object -Maximum).Maximum) } else { '' }
        , @(@{ t = $_.Name; bold = $true }, $tk.Count, @{ t = "$o"; fill = $(if ($o) { $RED }) }, @($tk | Where-Object { $_.priority -ge 3 }).Count,
            @($tk | Where-Object { $_.status -ne 2 }).Count, @($tk | Where-Object { $_.updated -and $_.updated -lt $now.AddDays(-7) }).Count, $oldest) })
    [void]$sb.Append((Table @(1900, 1000, 1300, 1300, 1400, 1500, 1238) @('Engineer', 'Open', 'Past due', 'Urgent / high', 'Waiting (not Open)', 'No update in 7 days', 'Oldest (days)') $hrows))
    foreach ($m in $Team) {
        $tk = @($fs.tickets[$m.Name] | Sort-Object @{ e = { if ($_.due -and $_.due -lt $now) { 0 } else { 1 } } }, @{ e = { $_.priority }; Descending = $true }, created)
        if (-not $tk.Count) { continue }
        [void]$sb.Append((SubHead $m.Name ((Plural $tk.Count 'open ticket' 'open tickets') + ', ' + @($tk | Where-Object { $_.due -and $_.due -lt $now }).Count + ' past due')))
        $show = @($tk | Select-Object -First $MaxTicketsPerEngineer)
        [void]$sb.Append((Table @(900, 3838, 900, 1300, 800, 1200) @('Ticket', 'Subject', 'Priority', 'Status', 'Age', 'Due') @($show | ForEach-Object {
            $late = $_.due -and $_.due -lt $now
            , @(@{ t = "#$($_.id)"; url = ('https://{0}/a/tickets/{1}' -f $FreshserviceDomain, $_.id) }, $(if ($_.subject.Length -gt 80) { $_.subject.Substring(0, 77) + '...' } else { $_.subject }),
                @{ t = "$($PRIO[$_.priority])"; fill = $(if ($_.priority -ge 4) { $RED } elseif ($_.priority -eq 3) { $AMBER }) },
                $(if ($fs.statusName.ContainsKey($_.status)) { $fs.statusName[$_.status] } else { "$($_.status)" }),
                $(if ($_.created) { '{0} d' -f [int]($now - $_.created).TotalDays } else { '' }),
                @{ t = $(if ($_.due) { Fmt-Short $_.due } else { '' }); fill = $(if ($late) { $RED }) }) })))
        if ($tk.Count -gt $show.Count) { [void]$sb.Append((Note ('...and {0} more in Freshservice.' -f ($tk.Count - $show.Count)))) }
    }
    [void]$sb.Append((Note 'From Freshservice (IT workspace) when this agenda was prepared: tickets assigned to each engineer and not Resolved or Closed. Red = past its due time. Click a ticket number to open it.'))
    $blkHelpdesk = $sb.ToString()
}

# ------------------------------------------------------------------ block: change requests needing action
$shown = @{}; foreach ($t in $tasks) { if ($t.change -and ($t.discuss -or ($t.lead -and -not $t.done -and ($t.inprog -or $t.starting)))) { $shown[$t.change.ref] = $true } }
$needs = @($teamChanges | Where-Object { -not $shown.ContainsKey($_.ref) -and (-not $_.start -or $_.start -le $today.AddDays(14)) } | Sort-Object { if ($_.start) { $_.start } else { [datetime]::MaxValue } })
$blkChanges = if (-not $needs.Count) { Text "No other open change requests start in the next two weeks. $($shown.Count) are shown against their tasks in items 4 and 5." } else {
    (Text "Open change requests for the team starting in the next two weeks and not listed elsewhere on this agenda. $($shown.Count) more are shown against their tasks in items 4 and 5.") +
    (Table @(1000, 3638, 1500, 1200, 1100, 1200) @('Change', 'Subject', 'Agent', 'Status', 'Start', 'Link') @($needs | ForEach-Object {
        $late = $_.start -and $_.start -lt $today -and $_.status -eq 'Open'
        , @(@{ t = $_.ref; fill = $(if ($late) { $RED }) }, $(if ($_.subject.Length -gt 70) { $_.subject.Substring(0, 67) + '...' } else { $_.subject }), (Get-Member $_.agent).Name, $_.status, (Fmt-Day $_.start), @{ t = 'Open'; url = $_.link }) })) +
    (Note 'Red: the planned start has passed and the change is still Open. Submit it or move the dates.')
}

# ------------------------------------------------------------------ block: maintenance this month (team changes with a window this month)
$mStart = New-Object datetime $MeetingDate.Year, $MeetingDate.Month, 1; $mEnd = $mStart.AddMonths(1).AddDays(-1)
$maint = @($teamChanges | Where-Object { $_.start -and $_.start -le $mEnd -and $(if ($_.end) { $_.end } else { $_.start }) -ge $mStart } | Sort-Object start)
$monthName = $MeetingDate.ToString('MMMM yyyy', $inv)
$blkMaint = if (-not $maint.Count) { Text "No team change windows in $monthName." } else {
    (Text "$(Plural $maint.Count 'change window' 'change windows') for the team in $monthName (Freshservice change requests). Mention anything that affects users or needs a comms note.") +
    (Table @(1000, 4338, 1500, 1600, 1200) @('Change', 'Subject', 'Who', 'Window', 'Status') @($maint | ForEach-Object {
        , @(@{ t = $_.ref; url = $_.link }, $(if ($_.subject.Length -gt 80) { $_.subject.Substring(0, 77) + '...' } else { $_.subject }), (Get-Member $_.agent).Name, (Window $_), $_.status) }))
}
$blkMaint += Note 'Full calendar: LifeCycle Management > Maintenance.'

# ------------------------------------------------------------------ fill the template
$fields = [ordered]@{
    '{{GENERATED}}' = '{0} (workbook saved {1})' -f (Get-Date).ToString('d MMMM yyyy HH:mm', $inv), $wbInfo.LastWriteTime.ToString('d MMM HH:mm', $inv)
    '{{MEETING_DATE}}' = Fmt-Long $MeetingDate; '{{MEETING_TIME}}' = $MeetingTime; '{{LOCATION}}' = $Location
    '{{CHAIR}}' = $Chair; '{{MINUTES}}' = $Minutes; '{{ATTENDEES}}' = (@($Team.Name) + $Cio) -join ', '
    '{{CIO_TITLE}}' = $CioTitle; '{{CIO}}' = $Cio; '{{NEXT_MEETING}}' = Fmt-Long $nextMeeting
}
$blocks = [ordered]@{ ACTIONS = $blkActions; SUMMARY = $blkSummary; DISCUSS = $blkDiscuss; ENGINEERS = $blkEngineers; HELPDESK = $blkHelpdesk; CHANGES = $blkChanges; MAINTENANCE = $blkMaint }

Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$work = Join-Path ([IO.Path]::GetTempPath()) ('agenda-' + [guid]::NewGuid().ToString('N') + '.docx')
Copy-Item -LiteralPath $TemplatePath -Destination $work
$utf8 = New-Object Text.UTF8Encoding($false)
function Read-Entry($zip, $name) { $e = $zip.GetEntry($name); $sr = New-Object IO.StreamReader($e.Open(), $utf8); try { $sr.ReadToEnd() } finally { $sr.Dispose() } }
function Write-Entry($zip, $name, $text) { $zip.GetEntry($name).Delete(); $e = $zip.CreateEntry($name); $sw = New-Object IO.StreamWriter($e.Open(), $utf8); try { $sw.Write($text) } finally { $sw.Dispose() } }
$zip = [IO.Compression.ZipFile]::Open($work, 'Update')
try {
    $doc = Read-Entry $zip 'word/document.xml'
    if ($CioTitle -eq '') { $doc = $doc.Replace('{{CIO}}, {{CIO_TITLE}}', '{{CIO}}') }
    foreach ($k in $blocks.Keys) {
        $marker = "{{BLOCK:$k}}"; $p = $doc.IndexOf($marker)
        if ($p -lt 0) { throw "Template has no $marker - is it the OPs team meeting template?" }
        $a = [Math]::Max($doc.LastIndexOf('<w:p ', $p), $doc.LastIndexOf('<w:p>', $p)); $b = $doc.IndexOf('</w:p>', $p) + 6
        $doc = $doc.Substring(0, $a) + $blocks[$k] + $doc.Substring($b)
    }
    foreach ($k in $fields.Keys) { $doc = $doc.Replace($k, (X $fields[$k])) }
    if ($doc -match '\{\{[A-Z_:]+\}\}') { Write-Warning "Unfilled placeholder in the template: $($Matches[0])" }
    [void]([xml]$doc)                                    # refuse to save a broken document
    Write-Entry $zip 'word/document.xml' $doc
    foreach ($part in 'word/header1.xml', 'word/footer1.xml') {
        if ($zip.GetEntry($part)) { $t = Read-Entry $zip $part; $t2 = $t; foreach ($k in $fields.Keys) { $t2 = $t2.Replace($k, (X $fields[$k])) }; if ($t2 -ne $t) { Write-Entry $zip $part $t2 } }
    }
    if ($script:links.Count) {
        $rels = Read-Entry $zip 'word/_rels/document.xml.rels'
        $add = ($script:links | ForEach-Object { "<Relationship Id=`"$($_[0])`" Type=`"http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink`" Target=`"$(X $_[1])`" TargetMode=`"External`"/>" }) -join ''
        Write-Entry $zip 'word/_rels/document.xml.rels' ($rels.Replace('</Relationships>', $add + '</Relationships>'))
    }
} finally { $zip.Dispose() }
try { Copy-Item -LiteralPath $work -Destination $outFile -Force }
catch { throw "Could not save $outFile - is it open in Word? ($($_.Exception.Message))" }
finally { Remove-Item $work -Force -ErrorAction SilentlyContinue }
Write-Host "Agenda saved: $outFile" -ForegroundColor Green
try { Stop-Transcript | Out-Null } catch { }
