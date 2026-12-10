<#
.SYNOPSIS
  Loads the IT Operations work plan into the IT Infrastructure Teams Group plan in Planner,
  and pushes changes you flag.

.DESCRIPTION
  Reads the "Planner sync" tab of IT_Operations_Work_Plan_2026-2027.xlsx (or a CSV saved from it)
  and talks to Planner through Microsoft Graph.

  Modes
    Check   Read-only. Confirms the script can see the plan, lists its buckets and labels, and
            reports any label or bucket name in the workbook that the plan doesn't have.
    Push    Updates the existing Planner tasks on rows marked Push = Yes: title (adds the W number),
            start and due dates, priority, labels and description, and adds any missing assignees.
            The 45 tasks already in Planner come marked Push = Yes, so the first Push renames them.
    Load    Creates a Planner task for every row that has no PlannerTaskId, in the bucket and with
            the progress shown on the row. Writes planner-ids.csv for you to paste back.
    Number  Gives the next free W number to open team tasks that were created in Planner without one
            (adds "Wnnn " to the start of the title). Use -WhatIf first.
    Changes Drafts a Freshservice change request for each open task labelled 'Change request' that starts
            in the next 31 days (-ChangeDays), and puts a link to it on the Planner card. Add -Suggest to
            list likely candidates without the label. Needs -FsDomain; asks for your API key once.
    Pull    Read-only. Reads every task in the plan and writes planner-latest.csv beside the workbook
            (or to -PullFile), in the same columns as Planner's own export. The workbook's
            Planner import tab reads this file through Power Query: Data > Refresh All.
            Goals are not available through Microsoft Graph, so do a manual export now and then
            to check goal links.

  What the script never does
    - It never renames or deletes labels or buckets. Labels are matched by name to the plan's own.
    - It never removes an assignee unless you add -ReplaceAssignees.
    - On Push it doesn't move tasks between buckets or change progress unless you add
      -IncludeProgress, so the team's board stays as they left it.
    - It can't link tasks to goals. Microsoft Graph doesn't offer that as far as we know; link
      goals in Planner using the Goal column on the Planner sync tab.

.PARAMETER Path
  The workbook (.xlsx, needs the ImportExcel module) or a CSV UTF-8 copy of the Planner sync tab.

.PARAMETER PlanId
  Defaults to the IT Infrastructure Teams Group plan (from the Planner export of 22 Oct 2026).

.EXAMPLE
  .\Sync-WorkPlanToPlanner.ps1 -Path .\IT_Operations_Work_Plan_2026-2027.xlsx -Mode Pull
  .\Sync-WorkPlanToPlanner.ps1 -Path .\IT_Operations_Work_Plan_2026-2027.xlsx -Mode Check
  .\Sync-WorkPlanToPlanner.ps1 -Path .\IT_Operations_Work_Plan_2026-2027.xlsx -Mode Push -WhatIf
  .\Sync-WorkPlanToPlanner.ps1 -Path .\IT_Operations_Work_Plan_2026-2027.xlsx -Mode Push
  .\Sync-WorkPlanToPlanner.ps1 -Path .\IT_Operations_Work_Plan_2026-2027.xlsx -Mode Load -WhatIf

.NOTES
  Needs PowerShell 7+, Microsoft.Graph.Authentication and (for .xlsx) ImportExcel:
    Install-Module Microsoft.Graph.Authentication, ImportExcel -Scope CurrentUser
  Signs in as you with delegated permissions Tasks.ReadWrite, Group.Read.All, User.ReadBasic.All.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Path,
    [string] $PlanId = 'f2xOoLgQ2Ue1DqUju-JPrJcAH9O6',
    [string] $Mode = 'Check',   # Check, Push, Load, Pull, Number, Dates, Buckets, Setup, Labels, Changes
    [int] $UpNextDays = 30,
    [string[]] $Only,
    [string[]] $Exclude = @('Renewing the Azure SAML Certificate*'),
    [string[]] $TeamEmails = @('s.evans@cabi.org', 'J.Brown@cabi.org', 'K.Duffy@cabi.org', 'S.Steele@cabi.org', 'M.Sharma@cabi.org', 'E.Robinson@cabi.org'),
    [string] $PullFile,
    [string] $WorksheetName = 'Planner sync',
    [switch] $IncludeProgress,
    [switch] $ReplaceAssignees,
    [string] $OutFolder,
    # Changes mode (Freshservice)
    [string] $FsDomain,
    [string] $FsApiKey,
    [string] $RequesterEmail = 's.evans@cabi.org',
    [long] $RequesterId,
    [string] $ChangeLabel = 'Change request',
    [int] $ChangeDays = 31,
    [ValidateRange(1,20)] [int] $ChangeType = 2,  # used only if -ChangeTypeName isn't found: 1 Minor, 2 Standard, 3 Major, 4 Emergency
    [string] $ChangeTypeName = 'Pre-approved',     # matched against your change form's Change type choices (case and spaces ignored)
    [ValidateRange(1,4)] [int] $Risk = 1,         # 1 Low ... 4 Very high
    [ValidateRange(1,3)] [int] $Impact = 1,       # 1 Low, 2 Medium, 3 High
    [long] $GroupId,     # forces one agent group for every change; otherwise chosen by workstream label
    [hashtable] $GroupByLabel = @{ 'Security' = 17000379795; 'Cyber Action Plan' = 17000379795; 'Platforms & DevOps' = 17000379796 },
    [long] $DefaultGroupId = 17000379790,   # Systems
    [long[]] $ChangeGroupIds = @(17000379790, 17000379795, 17000379796, 17000379797),   # Systems, IT Security, DevOps Team, SOC (for Pull)
    [long] $WorkspaceId,
    [switch] $Suggest,
    # Pull: also fill the SharePoint dashboard lists on this site (any page or site address)
    [string] $SharePointSite,
    [int] $DashboardDays = 90,
    [int] $StaleChangeDays = 30,
    # Pull: also put the team's changes on this SharePoint calendar (an Events list on the same site)
    [string] $CalendarList,
    # DevOps: copy 'Platforms & DevOps' tasks to an Azure DevOps board (one way, Planner is the source of truth)
    [string] $AdoOrg,
    [string] $AdoProject,
    [string] $AdoAreaPath,
    [string] $AdoWorkItemType,
    [string] $AdoLabel = 'Platforms & DevOps',
    [string] $AdoTag = 'Planner',
    [string[]] $AdoExtraTags = @('Infrastructure'),
    [string] $AdoPat,
    # Agenda: the Monday DevOps meeting agenda
    [string[]] $AgendaLabels = @('Platforms & DevOps', 'AppDS'),
    [string[]] $AgendaChangeGroups = @('DevOps Team'),
    [DayOfWeek] $AgendaMeetingDay = 'Monday',
    [string] $AgendaTemplate = 'DevOps meeting agenda template.docx',
    [string] $MaintCalendar = 'LifeCycle Management/Maintenance/IT-Maintenance-Calendar-2026-2027-import.xlsx',   # same SharePoint library as Team Planning
    [string] $MaintDevOpsSystems = 'Kubernetes|AKS',   # DevOps agenda: calendar systems matching this, plus items linked to its W numbers   # in Team Planning / Team Meetings / Templates
    [string] $AgendaTime = '10:00 to 10:30',
    [string] $AgendaLocation = 'Microsoft Teams',
    # Report: the ops meeting workbook
    [string] $ReportFolder = 'Team Planning/Team Meetings',
    [DayOfWeek] $ReportMeetingDay = 'Friday',
    [string] $ReportTemplate = 'Ops meeting agenda template.docx',   # in Team Planning / Team Meetings / Templates
    [string] $ReportTime = '09:30 to 10:30',
    [string] $ReportLocation = 'Microsoft Teams',
    [string] $ReportChair = 'Steve Evans',
    [string] $ReportMinutes = 'To be confirmed',
    [string] $ReportCio = 'Chris Parker',          # gives a verbal update; left out of the task lists
    [string] $ReportCioTitle = 'Chief Information Officer',
    # Email the agenda link (unattended runs): 'true' to send. Recipients come from -ReportMailTo, else the Automation
    # variable AgendaMailTo (comma-separated), else the team emails. Needs Mail.Send (see Grant-WorkPlanAutomation.ps1 -IncludeMail).
    [string] $ReportMail,
    [string[]] $ReportMailTo,
    [string] $ReportMailFrom = 's.evans@cabi.org',
    [string[]] $ReportCore = @('Steve Evans', 'Jamie Brown', 'Kieran Duffy', 'Shawn Steele', 'Manu Sharma', 'Edward Robinson'),
    # Unattended (Azure Automation): sign in with the Automation account's managed identity, take the workbook
    # and csv files from the Team Planning folder in SharePoint and put the results back there
    [switch] $UseManagedIdentity,
    [string] $LibraryName = 'Documents',
    [string] $LibraryFolder = 'Team Planning',
    # Run several modes in one go (each runs separately, so one failing doesn't stop the rest)
    [string[]] $Modes,   # any of Number, Dates, Buckets, Changes, Pull
    # -Weekly = the whole routine with CABI's settings: Number, Dates, Buckets, Changes, Pull + SharePoint
    [string] $Weekly,    # 'true' (Azure Automation passes switches as text, so this is a string): -Weekly true
    [string] $TeamsWebhookUrl,
    # When to post the Teams summary: 'changes' (only when the run did something or failed), 'always', or 'failures'
    [ValidateSet('changes', 'always', 'failures')] [string] $TeamsPost = 'changes'
)

$ErrorActionPreference = 'Stop'

# Forgiving input (the Azure portal makes it easy to type ["Pull"] in the wrong box): accept JSON-style lists in
# Mode or Modes, any capitals, and treat several values in Mode as Modes
$allModes = @('Check', 'Push', 'Load', 'Pull', 'Number', 'Dates', 'Buckets', 'Setup', 'Labels', 'Changes', 'Report', 'DevOps', 'Agenda')
$split = { param($v) @("$v" -replace '[\[\]"'']', '' -split '[,;\s]+' | Where-Object { $_ }) }
$fix = { param($m) $hit = $allModes | Where-Object { $_ -ieq $m }; if (-not $hit) { throw "Unknown mode '$m'. Use one of: $($allModes -join ', ')" }; $hit }
$Modes = @($Modes | ForEach-Object { & $split $_ } | ForEach-Object { & $fix $_ })
$mList = @(& $split $Mode | ForEach-Object { & $fix $_ })
if ($mList.Count -gt 1 -or ($mList.Count -eq 1 -and "$Mode" -match '[\[,]' -and -not $Modes)) { $Modes = $mList; $PSBoundParameters['Modes'] = $Modes; $Mode = 'Check' }
elseif ($mList.Count -eq 1) { $Mode = $mList[0] }
if ($Modes) { $PSBoundParameters['Modes'] = $Modes } else { $Modes = $null }
$null = $PSBoundParameters.Remove('Mode'); if ($Mode -ne 'Check' -and -not $Modes) { $PSBoundParameters['Mode'] = $Mode }

# ---------------------------------------------------------------- Weekly / several modes (runs this script once per mode)
$isWeekly = "$Weekly".Trim() -match '^(\$?true|1|yes)$'
# Azure DevOps board for -Weekly (fill these in once known)
$defaultAdoOrg = ''; $defaultAdoProject = ''; $defaultAdoArea = ''
if ($isWeekly) {
    if (-not $Modes) { $Modes = @('Number', 'Dates', 'Buckets', 'Changes', 'Pull'); if ($AdoOrg -or $defaultAdoOrg) { $Modes += 'DevOps' } }
    $defaults = @{ Path = 'IT_Operations_Work_Plan_2026-2027.xlsx'; FsDomain = 'cabinternational.freshservice.com'; WorkspaceId = 4
                   SharePointSite = 'https://cabi852.sharepoint.com/sites/SystemsEngineering'; CalendarList = 'Ops Calendar' }
    if ($defaultAdoOrg) { $defaults.AdoOrg = $defaultAdoOrg; $defaults.AdoProject = $defaultAdoProject; if ($defaultAdoArea) { $defaults.AdoAreaPath = $defaultAdoArea } }
    foreach ($k in $defaults.Keys) { if (-not $PSBoundParameters.ContainsKey($k)) { $PSBoundParameters[$k] = $defaults[$k]; Set-Variable -Name $k -Value $defaults[$k] } }
    if ($env:AUTOMATION_ASSET_ACCOUNTID -or $env:AZUREPS_HOST_ENVIRONMENT -or $PSPrivateMetadata) { $PSBoundParameters['UseManagedIdentity'] = $true; $UseManagedIdentity = $true }
}
if ($Modes) {
    $self = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.ScriptBlock }
    if (-not $TeamsWebhookUrl -and $UseManagedIdentity) { try { $TeamsWebhookUrl = Get-AutomationVariable -Name 'TeamsWebhookUrl' } catch { } }
    $summary = @(); $failed = @(); $acted = $false
    foreach ($m in $Modes) {
        $p = @{} + $PSBoundParameters
        foreach ($k in 'Modes', 'Weekly', 'TeamsWebhookUrl', 'TeamsPost', 'Mode') { $p.Remove($k) }
        $p.Mode = $m
        Write-Output "===== $m ====="
        try {
            $o = & $self @p *>&1 | ForEach-Object { "$_" }
            $o | ForEach-Object { Write-Output $_ }
            $keep = @($o | Where-Object { $_ -match '^(Numbered|Moved|Dated|Created CHN|Linked|Labelled|Done\.|List |Calendar |Pulled|Found \d+ existing|Team totals|Report saved|Agenda saved|Agenda: |Agenda emailed|Created DevOps|DevOps: )' -or $_ -match 'open change\(s\) planned|No Freshservice agent|Could not|Couldn' })
            if ($o | Where-Object { $_ -match '^(Numbered|Moved|Dated|Labelled):\s|^Created CHN-|^Linked |^Report saved|^Agenda saved|^Created DevOps|^Updated DevOps' -or $_ -match "^(List|Calendar) '.*': ([1-9]\d* added|\d+ added, \d+ updated, [1-9]\d* removed)" -or $_ -match 'Could not|Couldn' }) { $acted = $true }
            $summary += "**$m**: " + $(if ($keep) { ($keep | Select-Object -First 8) -join ' | ' } else { 'nothing to do' })
        } catch {
            $failed += $m; $summary += "**$m FAILED**: $($_.Exception.Message)"; Write-Output "FAILED: $m - $($_.Exception.Message)"
        }
    }
    $head = if ($failed) { "Work plan sync: $($failed.Count) step(s) failed ($($failed -join ', '))" } else { 'Work plan sync completed' }
    Write-Output $head; $summary | ForEach-Object { Write-Output $_ }
    $post = switch ($TeamsPost) { 'always' { $true } 'failures' { [bool]$failed } default { [bool]$failed -or $acted } }
    if ($TeamsWebhookUrl -and -not $post) { Write-Output 'Nothing to report, so no Teams post.' }
    if ($TeamsWebhookUrl -and $post) {
        $card = @{ type = 'message'; attachments = @(@{ contentType = 'application/vnd.microsoft.card.adaptive'; content = @{
            '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; type = 'AdaptiveCard'; version = '1.4'
            body = @(@{ type = 'TextBlock'; size = 'Medium'; weight = 'Bolder'; text = "$head ($((Get-Date).ToString('ddd d MMM HH:mm')))"; wrap = $true }) +
                   @($summary | ForEach-Object { @{ type = 'TextBlock'; text = $_; wrap = $true; spacing = 'Small' } }) } }) }
        try { $null = Invoke-RestMethod -Method POST -Uri $TeamsWebhookUrl -ContentType 'application/json' -Body ($card | ConvertTo-Json -Depth 12) }
        catch { Write-Warning "Couldn't post to Teams: $($_.Exception.Message)" }
    }
    if ($failed) { throw $head }   # marks the Automation job as Failed, so its alert fires
    return
}
if (-not $Path) {
    # on a PC, find the workbook in the synced Team Planning folder
    $guess = Join-Path $env:USERPROFILE 'OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx'
    if (-not $UseManagedIdentity -and $env:USERPROFILE -and (Test-Path $guess)) { $Path = $guess; Write-Host "Using $Path" }
    else { throw 'Add -Path (the work plan workbook).' }
}

# ---------------------------------------------------------------- Unattended: managed identity + files from SharePoint
$spDrive = $null; $runStart = Get-Date
if ($UseManagedIdentity) {
    Connect-MgGraph -Identity -NoWelcome
    if (-not $SharePointSite) { throw 'Unattended runs need -SharePointSite (the Systems Engineering site).' }
    $su = [uri]$SharePointSite
    $spSite = Invoke-MgGraphRequest -Uri "v1.0/sites/$($su.Host):$(($su.AbsolutePath -split '/SitePages/')[0].TrimEnd('/'))" -OutputType Hashtable
    $spDrive = @((Invoke-MgGraphRequest -Uri "v1.0/sites/$($spSite.id)/drives" -OutputType Hashtable).value | Where-Object { $_.name -eq $LibraryName })[0]
    if (-not $spDrive) { throw "No document library called '$LibraryName' on $SharePointSite" }
    $spFolder = (($LibraryFolder -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $work = Join-Path ([IO.Path]::GetTempPath()) ('workplan-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work
    $wbName = Split-Path $Path -Leaf
    foreach ($f in @($wbName, 'freshservice-agents.csv', 'freshservice-changes.csv', 'planner-latest.csv', 'freshservice-changes-latest.csv')) {
        try { Invoke-MgGraphRequest -Uri "v1.0/drives/$($spDrive.id)/root:/$spFolder/$([uri]::EscapeDataString($f)):/content" -OutputFilePath (Join-Path $work $f) }
        catch { if ($f -eq $wbName) { throw "Couldn't download $f from '$LibraryFolder': $($_.Exception.Message)" } }
    }
    $Path = Join-Path $work $wbName; $OutFolder = $work
    if ($FsDomain -and -not $FsApiKey) { try { $FsApiKey = Get-AutomationVariable -Name 'FreshserviceApiKey' } catch { } }
    $runStart = Get-Date
}
if (-not $OutFolder) { $OutFolder = Split-Path -Parent (Resolve-Path $Path) }

# Labels the workbook sets. Only these are switched on or off; any other label on a task
# (progress %, 2026 Objective, Important Task and so on) is left as it is.
$ManagedLabelNames = @('Platforms & DevOps', 'Systems & Infrastructure', 'Security', 'Resilience & DR', 'Lifecycle & Refresh',
                       'Contracts & Governance', 'People & Skills', 'Cyber Action Plan', 'AppDS', 'Renewal', 'Hard deadline',
                       'Automation', 'Recurring',
                       # retired on team tasks (kept in the plan for other teams): switched off by Push and Labels
                       'Must Have', 'Should Have', 'Could Have', 'Wont Have', 'Urgent Task', 'Important Task')
# Flag labels are only ever added, never removed, so a flag the team set by hand stays.
$AddOnlyLabels = @('Cyber Action Plan', 'AppDS', 'Renewal', 'Hard deadline', 'Automation', 'Recurring')
# Bucket names (time horizons). Setup renames the old buckets to these.
$B_Now = 'This month'; $B_Next = 'Next 3 months'; $B_Later = 'Later'; $B_Blocked = 'Blocked / waiting'; $B_Done = 'Done'; $B_Prog = 'In progress'

# ---------------------------------------------------------------- Graph helpers
function Invoke-Graph {
    param([string] $Method = 'GET', [string] $Uri, $Body, [string] $ETag)
    $headers = @{}
    if ($ETag) { $headers['If-Match'] = $ETag }
    if ($Method -ne 'GET') { $headers['Prefer'] = 'return=representation' }
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 8 -Compress } else { $null }
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $req = @{ Method = $Method; Uri = $Uri; Headers = $headers; OutputType = 'Hashtable' }
            if ($json) { $req.Body = $json; $req.ContentType = 'application/json' }
            return Invoke-MgGraphRequest @req
        } catch {
            $status = $_.Exception.Response.StatusCode.value__
            if ($status -in 429, 503, 504 -and $attempt -lt 5) {
                Start-Sleep -Seconds (3 * $attempt)
                continue
            }
            throw
        }
    }
}

function Get-AllPages([string] $Uri) {
    $items = @()
    while ($Uri) {
        $page = Invoke-Graph -Uri $Uri
        $items += $page.value
        $Uri = $page.'@odata.nextLink'
    }
    return $items
}

function ConvertTo-PlannerDate([string] $IsoDate) {
    if ([string]::IsNullOrWhiteSpace($IsoDate)) { return $null }
    # Midday UTC so the date shows the same day in the UK and India.
    $d = [datetime]::ParseExact($IsoDate.Trim().Substring(0, 10), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    return $d.ToString('yyyy-MM-dd') + 'T12:00:00Z'
}

$UserCache = @{}
function Get-UserId([string] $Email) {
    $Email = $Email.Trim().ToLower()
    if (-not $UserCache.ContainsKey($Email)) {
        try { $UserCache[$Email] = (Invoke-Graph -Uri "v1.0/users/$Email`?`$select=id").id }
        catch { Write-Warning "No Entra ID user found for '$Email'; that person isn't assigned."; $UserCache[$Email] = $null }
    }
    return $UserCache[$Email]
}

function Get-Assignments([string] $AssignTo, $Existing) {
    $result = @{}
    foreach ($e in ($AssignTo -split ';' | Where-Object { $_.Trim() })) {
        $id = Get-UserId $e
        if ($id -and -not ($Existing -and $Existing.ContainsKey($id))) {
            $result[$id] = @{ '@odata.type' = '#microsoft.graph.plannerAssignment'; orderHint = ' !' }
        }
    }
    if ($ReplaceAssignees -and $Existing) {
        $wanted = @($AssignTo -split ';' | Where-Object { $_.Trim() } | ForEach-Object { Get-UserId $_ })
        foreach ($k in $Existing.Keys) { if ($k -notin $wanted) { $result[$k] = $null } }
    }
    return $result
}

function Get-Categories([string] $Labels) {
    $set = @{}
    foreach ($name in $ManagedLabelNames) { if ($name -notin $AddOnlyLabels -and $LabelMap.ContainsKey($name.ToLower())) { $set[$LabelMap[$name.ToLower()]] = $false } }
    foreach ($name in ($Labels -split ';' | Where-Object { $_.Trim() })) {
        $key = $name.Trim().ToLower()
        if ($LabelMap.ContainsKey($key)) { $set[$LabelMap[$key]] = $true }
    }
    return $set
}

function Set-TaskDescription([string] $TaskId, [string] $Text, [switch] $KeepExisting) {
    for ($i = 1; $i -le 4; $i++) {
        try {
            $details = Invoke-Graph -Uri "v1.0/planner/tasks/$TaskId/details"
            $new = $Text
            # Existing tasks keep their own notes; the plan summary goes on top, replacing an older one.
            if ($KeepExisting -and $details.description) {
                $old = $details.description -replace '(?s)^Plan ref:.*?Managed from the IT Operations work plan workbook\.\s*', ''
                $new = $Text.TrimEnd() + "`n`n" + $old.TrimStart()
            }
            Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$TaskId/details" -ETag $details.'@odata.etag' `
                -Body @{ description = $new } | Out-Null
            return
        } catch { Start-Sleep -Seconds (2 * $i) }
    }
    Write-Warning "Could not set the description on task $TaskId"
}

try {
# ---------------------------------------------------------------- read the workbook
$rows = @()
if ($Mode -ne 'Pull') {
    if ($Path -like '*.csv') {
        $rows = Import-Csv -Path $Path -Encoding UTF8
    } else {
        Import-Module ImportExcel
        # Read a temporary copy so the workbook can stay open in Excel.
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("workplan-" + [guid]::NewGuid().ToString('N') + '.xlsx')
        try {
            Copy-Item -LiteralPath $Path -Destination $tmp -ErrorAction Stop -WhatIf:$false
        } catch {
            throw "Could not read the workbook. If it is open in Excel desktop, save it and try again, or close it. ($($_.Exception.Message))"
        }
        try { $rows = Import-Excel -Path $tmp -WorksheetName $WorksheetName }
        finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue -WhatIf:$false }
    }
    $rows = @($rows | Where-Object { $_.ID -match '^W\d{3}$' })
    # Tidy pasted IDs: drop spaces, a leading apostrophe, or the ="..." wrapper from planner-ids.csv.
    foreach ($r in $rows) {
        $v = "$($r.PlannerTaskId)".Trim().TrimStart("'").Trim()
        if ($v -match '^="(.*)"$') { $v = $Matches[1] }
        $r.PlannerTaskId = $v
    }
    $broken = @($rows | Where-Object { $_.PlannerTaskId -and $_.PlannerTaskId -notmatch '^[A-Za-z0-9_-]{20,}$' })
    if ($broken) {
        Write-Warning "These rows have a damaged PlannerTaskId (for example #NAME?); fix them before Load or Push: $(($broken.ID) -join ', ')"
        Write-Warning 'Get the right ID from planner-latest.csv (Task ID column) and type it into a cell formatted as Text.'
    }
    Write-Host "Read $($rows.Count) rows from '$WorksheetName'."
}

$scopes = @('Tasks.ReadWrite', 'Group.Read.All', 'User.ReadBasic.All')
if ($SharePointSite) { $scopes += 'Sites.Manage.All' }   # create and update the dashboard lists
if (-not $UseManagedIdentity) { Connect-MgGraph -Scopes $scopes -NoWelcome }
$plan = Invoke-Graph -Uri "v1.0/planner/plans/$PlanId"
Write-Host "Plan: $($plan.title)"

$buckets = @{}
foreach ($b in (Get-AllPages "v1.0/planner/plans/$PlanId/buckets")) { $buckets[$b.name] = $b.id }
$details = Invoke-Graph -Uri "v1.0/planner/plans/$PlanId/details"
$LabelMap = @{}
foreach ($k in $details.categoryDescriptions.Keys) {
    $n = $details.categoryDescriptions[$k]
    if ($n) { $LabelMap[$n.Trim().ToLower()] = $k }
}

# ---------------------------------------------------------------- Freshservice connection (Changes, and Pull with -FsDomain)
if ($FsDomain -and $Mode -in @('Changes', 'Pull')) {
    $FsDomain = $FsDomain -replace '^https?://', '' -replace '/.*$', ''
    if (-not $FsApiKey) {
        if ($UseManagedIdentity) { throw "No Freshservice API key: add an encrypted Automation variable called FreshserviceApiKey." }
        $keyFile = Join-Path $env:APPDATA 'CabiWorkPlan\freshservice-key.xml'
        if (Test-Path $keyFile) { $sec = Import-Clixml $keyFile }
        else {
            $sec = Read-Host 'Freshservice API key (Profile settings > Your API key)' -AsSecureString
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $keyFile) -WhatIf:$false
            $sec | Export-Clixml $keyFile -WhatIf:$false   # encrypted for your Windows account on this PC only
        }
        $FsApiKey = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    $fsAuth = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($FsApiKey):X")) }
    function Invoke-Fs([string] $Method = 'GET', [string] $Uri, $Body) {
        for ($i = 1; $i -le 5; $i++) {
            try {
                $req = @{ Method = $Method; Uri = "https://$FsDomain/api/v2/$Uri"; Headers = $fsAuth; ContentType = 'application/json' }
                if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 8) }
                return Invoke-RestMethod @req
            } catch {
                $code = $_.Exception.Response.StatusCode.value__
                if ($code -eq 429 -and $i -lt 5) { Start-Sleep -Seconds (15 * $i); continue }
                $msg = $_.ErrorDetails.Message; if (-not $msg) { $msg = $_.Exception.Message }
                throw "Freshservice $Method $Uri failed ($code): $msg"
            }
        }
    }
    # Agent IDs: from freshservice-agents.csv beside the workbook (Email,AgentId), then the Freshservice API.
    # Many agent roles can't read the agent list (403), so the csv lets an admin fill the IDs in once.
    $agentFile = Join-Path $OutFolder 'freshservice-agents.csv'
    $fsAgents = @{}; $script:agentApiBlocked = $false
    if (Test-Path $agentFile) {
        foreach ($a in (Import-Csv $agentFile)) { if ("$($a.AgentId)".Trim() -match '^\d+$') { $fsAgents[$a.Email.Trim().ToLower()] = [long]$a.AgentId } }
    } else {
        @(@($RequesterEmail) + $TeamEmails | Select-Object -Unique | ForEach-Object { [pscustomobject]@{ Email = $_; AgentId = '' } }) |
            Export-Csv -Path $agentFile -NoTypeInformation -Encoding UTF8 -WhatIf:$false
        Write-Host "Created ${agentFile}: fill in each person's Freshservice agent ID if the API can't look them up."
    }
    function Get-FsAgentId([string] $Email) {
        $e = $Email.Trim().ToLower()
        if ($fsAgents.ContainsKey($e)) { return $fsAgents[$e] }
        $id = $null
        if (-not $script:agentApiBlocked) {
            try { $a = (Invoke-Fs -Uri "agents?email=$([uri]::EscapeDataString($e))").agents; if ($a) { $id = [long]$a[0].id } }
            catch {
                if ("$_" -match '\(403\)') { $script:agentApiBlocked = $true; Write-Warning "Your Freshservice role can't look up agents, so IDs come from $agentFile only." }
            }
        }
        if (-not $id) { Write-Warning "No Freshservice agent ID for $e (add it to $agentFile); changes for their tasks are created unassigned." }
        $fsAgents[$e] = $id
        return $id
    }
    $null = Invoke-Fs -Uri ('changes?per_page=1' + $(if ($WorkspaceId) { "&workspace_id=$WorkspaceId" } else { '' }))   # fails fast if the domain or key is wrong, or you can't see changes
}

# ---------------------------------------------------------------- Pull
if ($Mode -eq 'Pull') {
    if (-not $PullFile) { $PullFile = Join-Path (Split-Path -Parent (Resolve-Path $Path)) 'planner-latest.csv' }
    $tasks = Get-AllPages "v1.0/planner/plans/$PlanId/tasks"
    $bucketName = @{}
    foreach ($b in (Get-AllPages "v1.0/planner/plans/$PlanId/buckets")) { $bucketName[$b.id] = $b.name }
    $catName = @{}
    foreach ($k in $details.categoryDescriptions.Keys) { if ($details.categoryDescriptions[$k]) { $catName[$k] = $details.categoryDescriptions[$k] } }
    $names = @{}
    function Get-UserName([string] $Id) {
        if (-not $names.ContainsKey($Id)) {
            try { $names[$Id] = (Invoke-Graph -Uri "v1.0/users/$Id`?`$select=displayName").displayName } catch { $names[$Id] = $Id }
        }
        return $names[$Id]
    }
    $d = { param($v) if ($v) { ([datetime]$v).ToUniversalTime().ToString('yyyy-MM-dd') } else { '' } }
    $out = foreach ($t in $tasks) {
        $pc = [int]$t.percentComplete
        $pr = [int]$t.priority
        [pscustomobject][ordered]@{
            'Task ID'        = $t.id
            'Task Name'      = $t.title
            'Bucket'         = $bucketName[$t.bucketId]
            'Status'         = if ($pc -ge 100) { 'Completed' } elseif ($pc -gt 0) { 'In progress' } else { 'Not started' }
            'Priority'       = if ($pr -le 1) { 'Urgent' } elseif ($pr -le 4) { 'Important' } elseif ($pr -le 7) { 'Medium' } else { 'Low' }
            'Assigned To'    = (@($t.assignments.Keys) | ForEach-Object { Get-UserName $_ }) -join ';'
            'Start date'     = & $d $t.startDateTime
            'Due date'       = & $d $t.dueDateTime
            'Completed Date' = & $d $t.completedDateTime
            'Labels'         = (@($t.appliedCategories.Keys) | Where-Object { $t.appliedCategories[$_] } | ForEach-Object { $catName[$_] }) -join ';'
            'Created date'   = & $d $t.createdDateTime
            'Completed by'   = $(if ($t.completedBy.user.id) { Get-UserName $t.completedBy.user.id } else { '' })
        }
    }
    $out | Export-Csv -Path $PullFile -NoTypeInformation -Encoding UTF8
    Write-Host "Pulled $(@($out).Count) tasks to $PullFile"
    if ($FsDomain) {
        # Freshservice changes for the CIO snapshot: the team's groups, plus any change with a W number
        $wsq = if ($WorkspaceId) { "&workspace_id=$WorkspaceId" } else { '' }
        $stName = @{ 1 = 'Open'; 2 = 'Planning'; 3 = 'Awaiting approval'; 4 = 'Pending release'; 5 = 'Pending review'; 6 = 'Closed' }
        try {   # custom statuses (7, 8 ...) take their names from the change form
            $ff = Invoke-Fs -Uri ('change_form_fields' + $(if ($WorkspaceId) { "?workspace_id=$WorkspaceId" } else { '' }))
            $fields = @($ff.change_fields) + @($ff.fields) | Where-Object { $_ }
            $sf = $fields | Where-Object { $_.name -eq 'status' } | Select-Object -First 1
            foreach ($ch in @($sf.choices)) { if ($ch.id -and $ch.value) { $stName[[int]$ch.id] = $ch.value } }
        } catch { Write-Warning "Couldn't read the change status names; custom statuses show as numbers. ($_)" }
        $grpName = @{}
        foreach ($g in @((Invoke-Fs -Uri "groups?per_page=100$wsq").groups)) { $grpName[[long]$g.id] = $g.name }
        $agentName = @{}
        function Get-FsAgentName($Id) {
            if (-not $Id) { return '' }
            if (-not $agentName.ContainsKey([long]$Id)) {
                try { $a = (Invoke-Fs -Uri "agents/$Id").agent; $agentName[[long]$Id] = "$($a.first_name) $($a.last_name)".Trim() } catch { $agentName[[long]$Id] = "agent $Id" }
            }
            return $agentName[[long]$Id]
        }
        $fd = { param($v) if ($v) { ([datetime]$v).ToLocalTime().ToString('yyyy-MM-dd') } else { '' } }
        $chOut = @()
        for ($pg = 1; $pg -le 100; $pg++) {
            $batch = @((Invoke-Fs -Uri "changes?per_page=100&page=$pg$wsq").changes)
            foreach ($c in $batch) {
                $w = if ("$($c.subject)" -match '\bW(\d{3,4})\b') { 'W' + $Matches[1] } else { '' }
                if (-not $w -and $c.group_id -notin $ChangeGroupIds) { continue }
                $sn = if ($stName.ContainsKey([int]$c.status)) { $stName[[int]$c.status] } else { "Status $($c.status)" }
                $closed = ([int]$c.status -eq 6) -or ($sn -match 'clos|complet|cancel|reject|implemented|done')
                $cd = if ($c.PSObject.Properties['closed_at'] -and $c.closed_at) { $c.closed_at } elseif ($closed) { $c.updated_at } else { $null }
                $chOut += [pscustomobject][ordered]@{
                    'Change' = "CHN-$($c.id)"; 'W' = $w; 'Subject' = $c.subject; 'Status' = $sn; 'Closed' = $(if ($closed) { 'Yes' } else { 'No' })
                    'Agent' = (Get-FsAgentName $c.agent_id); 'Group' = $(if ($c.group_id) { $grpName[[long]$c.group_id] } else { '' })
                    'Planned start' = (& $fd $c.planned_start_date); 'Planned end' = (& $fd $c.planned_end_date)
                    'Created' = (& $fd $c.created_at); 'Closed date' = (& $fd $cd); 'Link' = "https://$FsDomain/a/changes/$($c.id)"
                    'Start (UTC)' = $(if ($c.planned_start_date) { ([datetime]$c.planned_start_date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' })
                    'End (UTC)' = $(if ($c.planned_end_date) { ([datetime]$c.planned_end_date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' })
                }
            }
            if ($batch.Count -lt 100) { break }
        }
        $chFile = Join-Path (Split-Path -Parent $PullFile) 'freshservice-changes-latest.csv'
        $chOut | Export-Csv -Path $chFile -NoTypeInformation -Encoding UTF8
        Write-Host "Pulled $(@($chOut).Count) team changes to $chFile"
    }
    if ($SharePointSite) {
        # ---- SharePoint dashboard lists: 'Planned work' (next 3 months) and 'Upcoming changes'
        $u = [uri]$SharePointSite
        $sitePath = ($u.AbsolutePath -split '/SitePages/')[0].TrimEnd('/')
        $site = Invoke-Graph -Uri "v1.0/sites/$($u.Host):$sitePath"
        Write-Host "SharePoint site: $($site.displayName)"
        function Sync-SpList([string] $Name, [array] $Cols, [array] $Items) {
            $lists = Get-AllPages "v1.0/sites/$($site.id)/lists?`$select=id,displayName"
            $list = $lists | Where-Object { $_.displayName -eq $Name } | Select-Object -First 1
            $colDefs = @(@{ name = 'Key'; displayName = 'Key'; text = @{} }) + @($Cols | ForEach-Object {
                $c = @{ name = $_.n; displayName = $_.d }
                if ($_.t -eq 'date') { $c.dateTime = @{ format = 'dateOnly' } } elseif ($_.t -eq 'note') { $c.text = @{ allowMultipleLines = $true } } else { $c.text = @{} }
                $c })
            if (-not $list) {
                if (-not $PSCmdlet.ShouldProcess($Name, 'Create SharePoint list')) { return }
                $list = Invoke-Graph -Method POST -Uri "v1.0/sites/$($site.id)/lists" -Body @{ displayName = $Name; columns = $colDefs; list = @{ template = 'genericList' } }
                Write-Host "Created list '$Name'"
            } else {
                $have = @((Get-AllPages "v1.0/sites/$($site.id)/lists/$($list.id)/columns").name)
                foreach ($c in $colDefs) { if ($c.name -notin $have -and $PSCmdlet.ShouldProcess("$Name.$($c.name)", 'Add column')) { $null = Invoke-Graph -Method POST -Uri "v1.0/sites/$($site.id)/lists/$($list.id)/columns" -Body $c } }
            }
            $base = "v1.0/sites/$($site.id)/lists/$($list.id)/items"
            $cur = @{}
            foreach ($it in (Get-AllPages "$base`?expand=fields&`$top=500")) { if ($it.fields.Key) { $cur["$($it.fields.Key)"] = $it } }
            # Compare like with like: Graph hands dates back as DateTime objects (and SharePoint may shift a date-only
            # value by the site's time zone), so dates are compared as calendar days, rounded to the nearest day
            $norm = {
                param($v)
                if ($v -is [datetime]) { $u = if ($v.Kind -eq 'Local') { $v.ToUniversalTime() } else { $v }; return $u.AddHours(12).ToString('yyyy-MM-dd') }
                $s = "$v".Trim()
                if ($s -match '^\d{4}-\d{2}-\d{2}T') { return ([datetime]::Parse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)).AddHours(12).ToString('yyyy-MM-dd') }
                return $s
            }
            $add = 0; $upd = 0; $del = 0; $seen = @{}
            foreach ($row in $Items) {
                $f = @{}; foreach ($k in $row.Keys) { $f[$k] = $row[$k] }
                foreach ($k in @($f.Keys)) { if ($null -eq $f[$k] -or "$($f[$k])" -eq '') { $f.Remove($k) } }   # blanks are left out
                $seen[$row.Key] = $true
                if ($cur.ContainsKey($row.Key)) {
                    $old = $cur[$row.Key].fields
                    $diff = @{}
                    foreach ($k in $row.Keys) { if ((& $norm $old[$k]) -ne (& $norm $row[$k])) { $diff[$k] = $(if ("$($row[$k])" -eq '') { $null } else { $row[$k] }) } }
                    if ($diff.Count -and $upd -lt 3) { Write-Verbose ("$Name / $($row.Key): " + (($diff.Keys | ForEach-Object { "$_ '$(& $norm $old[$_])' -> '$(& $norm $row[$_])'" }) -join '; ')) }
                    if ($diff.Count -and $PSCmdlet.ShouldProcess("$Name / $($row.Title)", 'Update')) { $null = Invoke-Graph -Method PATCH -Uri "$base/$($cur[$row.Key].id)/fields" -Body $diff; $upd++ }
                } elseif ($PSCmdlet.ShouldProcess("$Name / $($row.Title)", 'Add')) { $null = Invoke-Graph -Method POST -Uri $base -Body @{ fields = $f }; $add++ }
            }
            foreach ($k in $cur.Keys) { if (-not $seen.ContainsKey($k) -and $PSCmdlet.ShouldProcess("$Name / $($cur[$k].fields.Title)", 'Remove (no longer in range)')) { $null = Invoke-Graph -Method DELETE -Uri "$base/$($cur[$k].id)"; $del++ } }
            Write-Host "List '$Name': $add added, $upd updated, $del removed."
        }
        $iso = { param($s) if ($s) { "$($s)T00:00:00Z" } else { $null } }
        # Month to group by: the start month, or this month for anything that has already started
        $mon = { param($s) if ($s) { $m = [datetime]$s; $m0 = Get-Date -Day 1; if ($m -lt $m0.Date) { $m = $m0 }; $m.ToString('yyyy-MM MMM', [Globalization.CultureInfo]::InvariantCulture) } else { '' } }   # month names the same on a UK PC and in Azure
        $wsNames = @('Platforms & DevOps', 'Systems & Infrastructure', 'Security', 'Resilience & DR', 'Lifecycle & Refresh', 'Contracts & Governance', 'People & Skills')
        $today = (Get-Date).Date; $horizon = $today.AddDays($DashboardDays)
        $pw = foreach ($o in $out) {
            if ($o.'Task Name' -notmatch '^(W\d{3,4})\s+(.*)$') { continue }
            $done = $o.Status -eq 'Completed'
            # finished tasks stay on the page for 30 days after completion (the Done button)
            if ($done -and -not ($o.'Completed Date' -and [datetime]$o.'Completed Date' -ge $today.AddDays(-30))) { continue }
            $w = $Matches[1]; $nm = $Matches[2].Trim()
            if ($o.Bucket -in @('Documents')) { continue }
            $st = if ($o.'Start date') { [datetime]$o.'Start date' } else { $null }; $du = if ($o.'Due date') { [datetime]$o.'Due date' } else { $null }
            $first = if ($st) { $st } else { $du }
            if (-not ($done -or $o.Status -eq 'In progress' -or ($first -and $first -le $horizon -and (-not $du -or $du -ge $today.AddDays(-30))))) { continue }
            $labs = @($o.Labels -split ';' | Where-Object { $_ })
            @{ Key = $w; Title = $nm; WNumber = $w; Owner = ((@($o.'Assigned To' -split ';') | Where-Object { $_ -and $_ -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-' -and $_ -notmatch '^[A-Za-z0-9_-]{28}$' }) -join ', '); Workstream = (@($labs | Where-Object { $_ -in $wsNames }) -join ', ')
               Bucket = $o.Bucket; Status = $o.Status; Priority = $o.Priority; StartDate = (& $iso $o.'Start date'); DueDate = (& $iso $o.'Due date')
               Month = (& $mon $(if ($o.'Start date') { $o.'Start date' } else { $o.'Due date' }))
               ChangeNeeded = $(if (@($labs | Where-Object { $_ -ieq $ChangeLabel }).Count) { 'Yes' } else { '' })
               Phase = $(if ($done) { 'Done' } elseif ($o.Bucket -like 'Blocked*') { 'Blocked' } elseif ($o.Status -eq 'In progress') { 'In progress' } else { 'Not started' })
               Completed = (& $iso $o.'Completed Date') }
        }
        Sync-SpList 'Planned work' @(
            @{ n = 'WNumber'; d = 'W number' }, @{ n = 'Owner'; d = 'Owner' }, @{ n = 'Workstream'; d = 'Workstream' }, @{ n = 'Bucket'; d = 'Bucket' },
            @{ n = 'Status'; d = 'Status' }, @{ n = 'Priority'; d = 'Priority' }, @{ n = 'StartDate'; d = 'Start'; t = 'date' }, @{ n = 'DueDate'; d = 'Due'; t = 'date' },
            @{ n = 'Month'; d = 'Month' }, @{ n = 'ChangeNeeded'; d = 'Change needed' }, @{ n = 'Phase'; d = 'Phase' },
            @{ n = 'Completed'; d = 'Completed'; t = 'date' }) @($pw)
        if ($FsDomain -and $chOut) {
            $stale = @()
            $uc = foreach ($c in $chOut) {
                $ps = if ($c.'Planned start') { [datetime]$c.'Planned start' } else { $null }
                $cdt = if ($c.'Closed date') { [datetime]$c.'Closed date' } else { $null }
                if ($c.Closed -eq 'Yes' -and -not ($cdt -and $cdt -ge $today.AddDays(-30))) { continue }   # closed more than 30 days ago
                if ($c.Closed -ne 'Yes' -and $ps -and $ps -gt $horizon) { continue }
                # Open changes whose planned window ended long ago are stale (never closed in Freshservice): leave them off the page
                $pe = if ($c.'Planned end') { [datetime]$c.'Planned end' } elseif ($ps) { $ps } else { [datetime]$c.Created }
                if ($c.Closed -ne 'Yes' -and $pe -lt $today.AddDays(-$StaleChangeDays)) { $stale += $c; continue }
                @{ Key = $c.Change; Title = $c.Subject; ChangeId = $c.Change; WNumber = $c.W; Status = $c.Status; Closed = $c.Closed
                   Phase = $(if ($c.Closed -eq 'Yes') { 'Closed' } elseif ($c.Status -match 'progress|implement') { 'In progress' } else { 'Open' }); Agent = $c.Agent; AgentGroup = $c.Group
                   PlannedStart = (& $iso $c.'Planned start'); PlannedEnd = (& $iso $c.'Planned end'); Month = (& $mon $c.'Planned start'); Link = $c.Link }
            }
            Sync-SpList 'Upcoming changes' @(
                @{ n = 'ChangeId'; d = 'Change' }, @{ n = 'WNumber'; d = 'W number' }, @{ n = 'Status'; d = 'Status' }, @{ n = 'Closed'; d = 'Closed' }, @{ n = 'Phase'; d = 'Phase' },
                @{ n = 'Agent'; d = 'Agent' }, @{ n = 'AgentGroup'; d = 'Group' }, @{ n = 'PlannedStart'; d = 'Planned start'; t = 'date' },
                @{ n = 'PlannedEnd'; d = 'Planned end'; t = 'date' }, @{ n = 'Month'; d = 'Month' }, @{ n = 'Link'; d = 'Link' }) @($uc)
            if ($stale) {
                $sf = Join-Path (Split-Path -Parent $PullFile) 'freshservice-stale-changes.csv'
                $stale | Sort-Object { $_.'Planned end' } | Export-Csv -Path $sf -NoTypeInformation -Encoding UTF8
                Write-Warning "$($stale.Count) open change(s) planned to finish more than $StaleChangeDays days ago were left off the page. Close or update them in Freshservice: see $sf"
            }

            # ---- Ops Calendar: one event per change (title starts "CHN-nnn:"), over its planned window.
            # Only the script's own CHN- events are touched; anything people add by hand is left alone. Nothing is
            # deleted, so the calendar keeps a history; closed changes stay with "Closed" in their location line.
            if ($CalendarList) {
                try {
                    $cal = Get-AllPages "v1.0/sites/$($site.id)/lists?`$select=id,displayName" | Where-Object { $_.displayName -eq $CalendarList } | Select-Object -First 1
                    if (-not $cal) { throw "no list called '$CalendarList' on the site" }
                    $cbase = "v1.0/sites/$($site.id)/lists/$($cal.id)/items"
                    $cur = @{}
                    foreach ($it in (Get-AllPages "$cbase`?expand=fields&`$top=500")) { if ("$($it.fields.Title)" -match '^(CHN-\d+):') { $cur[$Matches[1]] = $it } }
                    $u = { param($v) if ($null -eq $v -or "$v" -eq '') { '' } else { $d = if ($v -is [datetime]) { $v } else { [datetime]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) }; $(if ($d.Kind -eq 'Local') { $d.ToUniversalTime() } else { $d }).ToString('yyyy-MM-ddTHH:mm') } }
                    $ca = 0; $cu = 0
                    foreach ($c in $chOut) {
                        if (-not $c.'Start (UTC)') { continue }
                        $sd = [datetime]::Parse($c.'Start (UTC)', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
                        $ed = if ($c.'End (UTC)') { [datetime]::Parse($c.'End (UTC)', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) } else { $sd.AddHours(1) }
                        if ($ed -le $sd) { $ed = $sd.AddHours(1) }
                        $have = $cur.ContainsKey($c.Change)
                        # new events only for changes in range and not stale; existing ones are kept up to date
                        if (-not $have) {
                            if ($sd -lt $today.AddDays(-60) -or $sd -gt $horizon) { continue }
                            if ($c.Closed -ne 'Yes' -and $ed -lt $today.AddDays(-$StaleChangeDays)) { continue }
                        }
                        $f = @{ Title = "$($c.Change): $($c.Subject)"; EventDate = $sd.ToString('yyyy-MM-ddTHH:mm:ssZ'); EndDate = $ed.ToString('yyyy-MM-ddTHH:mm:ssZ')
                                Location = (@($c.Status, $c.Agent, $c.Group) | Where-Object { $_ }) -join ' · '
                                Description = "<p><a href=""$($c.Link)"">Open $($c.Change) in Freshservice</a></p><p>Status: $([Net.WebUtility]::HtmlEncode($c.Status)). Agent: $([Net.WebUtility]::HtmlEncode($c.Agent)).$(if ($c.W) { " Work plan task: $($c.W)." })</p>" }
                        if ($have) {
                            $o = $cur[$c.Change].fields
                            if ("$($o.Title)" -ne $f.Title -or "$($o.Location)" -ne $f.Location -or (& $u $o.EventDate) -ne (& $u $f.EventDate) -or (& $u $o.EndDate) -ne (& $u $f.EndDate)) {
                                if ($PSCmdlet.ShouldProcess("$CalendarList / $($c.Change)", 'Update event')) { $null = Invoke-Graph -Method PATCH -Uri "$cbase/$($cur[$c.Change].id)/fields" -Body $f; $cu++ }
                            }
                        } elseif ($PSCmdlet.ShouldProcess("$CalendarList / $($c.Change)", 'Add event')) { $null = Invoke-Graph -Method POST -Uri $cbase -Body @{ fields = $f }; $ca++ }
                    }
                    Write-Host "Calendar '$CalendarList': $ca added, $cu updated."
                } catch { Write-Warning "Couldn't update the calendar '$CalendarList': $($_.Exception.Message)" }
            }
        }
    }
    Write-Host 'Open the workbook and choose Data > Refresh All.'
    return
}

# ---------------------------------------------------------------- Number
# Gives the next free W number to every open task in the plan that has no W number yet and is assigned
# to someone in the team (other teams' tasks in the same plan are left alone). Adds "Wnnn " to the start
# of the title. Run it with -WhatIf first. The task joins the work plan rows at the next workbook update.
if ($Mode -eq 'Number') {
    $tasks = Get-AllPages "v1.0/planner/plans/$PlanId/tasks"
    $teamIds = @($TeamEmails | ForEach-Object { try { Get-UserId $_ } catch { $null } } | Where-Object { $_ })
    $used = @($tasks | ForEach-Object { if ($_.title -match '^W(\d{3,4})\b') { [int]$Matches[1] } })
    $used += @($rows | ForEach-Object { if ($_.ID -match '^W(\d{3,4})$') { [int]$Matches[1] } })
    $next = [int](($used | Measure-Object -Maximum).Maximum) + 1
    $doneBuckets = @(Get-AllPages "v1.0/planner/plans/$PlanId/buckets" | Where-Object { $_.name -eq 'Complete' } | ForEach-Object { $_.id })
    $todo = @($tasks | Where-Object {
        $title = $_.title.Trim()
        $_.percentComplete -lt 100 -and $title -notmatch '^W\d{3,4}\b' -and $_.bucketId -notin $doneBuckets -and
        (@($_.assignments.Keys) | Where-Object { $_ -in $teamIds }).Count -gt 0 -and
        (-not $Only -or @($Only | Where-Object { $title -like $_ }).Count -gt 0) -and
        @($Exclude | Where-Object { $title -like $_ }).Count -eq 0
    } | Sort-Object createdDateTime)
    if (-not $todo.Count) { Write-Host 'Every open team task already has a W number.'; return }
    $done = 0
    foreach ($t in $todo) {
        $newTitle = 'W' + ([int]$next).ToString('000') + ' ' + $t.title.Trim()
        if ($newTitle.Length -gt 255) { $newTitle = $newTitle.Substring(0, 255) }
        if ($PSCmdlet.ShouldProcess($t.title, "Rename to '$newTitle'")) {
            try {
                $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)" -Body @{ title = $newTitle } -ETag $t.'@odata.etag'
                Write-Host "Numbered: $newTitle"
                $done++
            } catch { Write-Warning "Could not rename '$($t.title)': $($_.Exception.Message)" }
        }
        $next++
    }
    Write-Host "Done. Numbered $done task(s). Run a Pull and Refresh All; send planner-latest.csv to add them to the work plan rows."
    return
}

# ---------------------------------------------------------------- Dates
# Fills in a missing start or due date in Planner from the work plan's planned dates.
# Never changes a date that is already set in Planner. Skips done and deferred rows. Use -WhatIf first.
if ($Mode -eq 'Dates') {
    $byId = @{}
    foreach ($t in (Get-AllPages "v1.0/planner/plans/$PlanId/tasks")) { $byId[$t.id] = $t }
    $n = 0
    foreach ($r in $rows) {
        $id = "$($r.PlannerTaskId)".Trim()
        if (-not $id -or -not $byId.ContainsKey($id) -or "$($r.Progress)" -eq '100') { continue }
        $t = $byId[$id]
        if ($t.percentComplete -ge 100) { continue }
        $body = @{}
        $hasStart = [bool]$t.startDateTime; $hasDue = [bool]$t.dueDateTime
        $planStart = ConvertTo-PlannerDate "$($r.Start)"; $planDue = ConvertTo-PlannerDate "$($r.Due)"
        if (-not $hasDue -and $planDue) {
            if ($hasStart -and ([datetime]$planDue) -lt ([datetime]$t.startDateTime)) { } else { $body.dueDateTime = $planDue }
        }
        if (-not $hasStart -and $planStart) {
            $dueNow = if ($body.dueDateTime) { $body.dueDateTime } elseif ($hasDue) { $t.dueDateTime } else { $null }
            if ($dueNow -and ([datetime]$planStart) -gt ([datetime]$dueNow)) { $body.startDateTime = $dueNow } else { $body.startDateTime = $planStart }
        }
        if (-not $body.Count) { continue }
        $what = (@($body.Keys | ForEach-Object { "$($_ -replace 'DateTime','') $($body[$_].Substring(0,10))" }) -join ', ')
        if ($PSCmdlet.ShouldProcess("$($r.ID) $($t.title)", "Set $what")) {
            try {
                $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$id" -Body $body -ETag $t.'@odata.etag'
                Write-Host "Dated: $($r.ID) ($what)"; $n++
            } catch { Write-Warning "Could not date $($r.ID): $($_.Exception.Message)" }
        }
    }
    Write-Host "Done. Added dates to $n task(s). Existing Planner dates were not changed."
    return
}

# ---------------------------------------------------------------- Buckets
# Moves team tasks forward through the time-horizon buckets: Later -> Next 3 months when the start or due
# date is within 90 days; -> This month when it is within -UpNextDays (default 30) or work has started;
# started work (more than 0%) -> In progress, if the plan has an 'In progress' bucket;
# anything 100% -> Done. Never moves a task backwards; never touches Blocked / waiting or other teams' tasks.
if ($Mode -eq 'Buckets') {
    $tasks = Get-AllPages "v1.0/planner/plans/$PlanId/tasks"
    foreach ($need in $B_Now, $B_Next, $B_Later, $B_Done) { if (-not $buckets.ContainsKey($need)) { throw "No '$need' bucket in the plan. Run -Mode Setup first." } }
    $hasProg = $buckets.ContainsKey($B_Prog)
    $rank = @{ $buckets[$B_Later] = 0; $buckets[$B_Next] = 1; $buckets[$B_Now] = 2; $buckets[$B_Done] = 4 }
    if ($hasProg) { $rank[$buckets[$B_Prog]] = 3 }
    $teamIds = @($TeamEmails | ForEach-Object { try { Get-UserId $_ } catch { $null } } | Where-Object { $_ })
    $today = (Get-Date).Date; $soon = $today.AddDays($UpNextDays); $next = $today.AddDays(90)
    $n = 0
    foreach ($t in $tasks) {
        $isTeam = ($t.title -match '^W\d{3,4}\b') -or ((@($t.assignments.Keys) | Where-Object { $_ -in $teamIds }).Count -gt 0)
        if (-not $isTeam -or -not $rank.ContainsKey($t.bucketId)) { continue }   # Blocked / waiting and unknown buckets are left alone
        $st = if ($t.startDateTime) { ([datetime]$t.startDateTime).Date } else { $null }
        $du = if ($t.dueDateTime) { ([datetime]$t.dueDateTime).Date } else { $null }
        $first = @($st, $du) | Where-Object { $_ } | Sort-Object | Select-Object -First 1
        $to = if ($t.percentComplete -ge 100) { $B_Done }
              elseif ($t.percentComplete -gt 0 -and $hasProg) { $B_Prog }
              elseif ($t.percentComplete -gt 0 -or ($first -and $first -le $soon)) { $B_Now }
              elseif ($first -and $first -le $next) { $B_Next }
              else { $B_Later }
        if ($rank[$buckets[$to]] -le $rank[$t.bucketId]) { continue }   # forward only
        $fromName = ($buckets.GetEnumerator() | Where-Object { $_.Value -eq $t.bucketId }).Key
        if ($PSCmdlet.ShouldProcess($t.title, "Move from '$fromName' to '$to'")) {
            try {
                $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)" -Body @{ bucketId = $buckets[$to] } -ETag $t.'@odata.etag'
                Write-Host "Moved: $($t.title)  ($fromName -> $to)"; $n++
            } catch { Write-Warning "Could not move '$($t.title)': $($_.Exception.Message)" }
        }
    }
    Write-Host "Done. Moved $n task(s)."
    return
}

# ---------------------------------------------------------------- Changes (Freshservice)
# Drafts a Freshservice change request for each open team task labelled 'Change request' in Planner
# that starts (or, with no start date, is due) in the next -ChangeDays days (default 31), and links the two:
# the change gets the W number, Planner task and plan notes; the Planner card gets a link to the change.
# A task that already has a Freshservice change link is skipped, so it is safe to run every week.
# Changes are created as Open (draft): the engineer completes impact, rollout and backout, then submits
# it for approval as normal. -Suggest lists likely candidates in the window that have no label yet.
if ($Mode -eq 'Changes') {
  $fsOn = (-not $Suggest) -or [bool]$FsDomain   # -Suggest without -FsDomain only reads Planner
  if ($fsOn) {
        if (-not $FsDomain) { throw "Add -FsDomain, for example -FsDomain yourcompany.freshservice.com" }
        $requesterId = if ($RequesterId) { $RequesterId } elseif (-not $Suggest) { Get-FsAgentId $RequesterEmail } else { 1 }
        if (-not $requesterId) { throw "Need your own Freshservice agent ID as the requester: add it to $agentFile next to $RequesterEmail, or use -RequesterId 12345." }
  }
    # Change type by name from the change form (for example Pre-approved), falling back to -ChangeType
    if ($fsOn -and $ChangeTypeName -and -not $PSBoundParameters.ContainsKey('ChangeType')) {
        try {
            $ff = Invoke-Fs -Uri ('change_form_fields' + $(if ($WorkspaceId) { "?workspace_id=$WorkspaceId" } else { '' }))
            $fields = @($ff.change_fields) + @($ff.fields) | Where-Object { $_ }
            $tf = $fields | Where-Object { $_.name -eq 'change_type' } | Select-Object -First 1
            $norm = { param($x) ("$x" -replace '[^a-z0-9]', '').ToLower() }
            $hit = @($tf.choices) | Where-Object { (& $norm $_.value) -eq (& $norm $ChangeTypeName) } | Select-Object -First 1
            if ($hit) { $ChangeType = [int]$hit.id; Write-Host "Change type: $($hit.value) ($ChangeType)" }
            else { Write-Warning "No change type called '$ChangeTypeName' (choices: $((@($tf.choices) | ForEach-Object { "$($_.id)=$($_.value)" }) -join ', ')). Using type $ChangeType." }
        } catch { Write-Warning "Couldn't read the change types from Freshservice; using type $ChangeType. ($_)" }
    }
    # Changes already in Freshservice, by the W number in their subject, so none are raised twice
    $existing = @{}
    if ($fsOn) {
        $wsq = if ($WorkspaceId) { "&workspace_id=$WorkspaceId" } else { '' }
        $stName = @{ 1 = 'Open'; 2 = 'Planning'; 3 = 'Awaiting approval'; 4 = 'Pending release'; 5 = 'Pending review'; 6 = 'Closed' }
        for ($pg = 1; $pg -le 100; $pg++) {
            $batch = @((Invoke-Fs -Uri "changes?per_page=100&page=$pg$wsq").changes)
            foreach ($c in $batch) {
                foreach ($m in [regex]::Matches("$($c.subject)", '\bW(\d{3,4})\b')) {
                    $w = 'W' + $m.Groups[1].Value
                    if (-not $existing.ContainsKey($w)) { $existing[$w] = @() }
                    $existing[$w] += [pscustomobject]@{ Id = $c.id; Status = [int]$c.status; StatusName = $(if ($stName.ContainsKey([int]$c.status)) { $stName[[int]$c.status] } else { "status $($c.status)" }); Subject = $c.subject; Created = $c.created_at }
                }
            }
            if ($batch.Count -lt 100) { break }
        }
        Write-Host "Found $(@($existing.Values | ForEach-Object { $_ }).Count) existing change(s) with a W number in the subject, for $($existing.Count) task(s)."
    }
    function Get-ExistingChange([string] $Title) {
        if ($Title -notmatch '^(W\d{3,4})\b' -or -not $existing.ContainsKey($Matches[1])) { return $null }
        $all = @($existing[$Matches[1]] | Sort-Object Created -Descending)
        $open = @($all | Where-Object { $_.Status -ne 6 })
        if ($open) { return $open[0] } else { return $all[0] }
    }
    # Links a change to a Planner card two ways: a line at the end of the card's Notes (always visible and
    # clickable), and an attachment link. Safe to repeat: nothing is added twice.
    function Add-ChangeLink([string] $TaskId, [long] $ChangeId) {
        $url = "https://$FsDomain/a/changes/$ChangeId"
        $key = $url -replace '%', '%25' -replace '\.', '%2E' -replace ':', '%3A' -replace '@', '%40' -replace '#', '%23'
        for ($i = 1; $i -le 4; $i++) {
            try {
                $d = Invoke-Graph -Uri "v1.0/planner/tasks/$TaskId/details"
                $body = @{}
                $refs = @($d.references.Keys | ForEach-Object { [uri]::UnescapeDataString($_) })
                if ($url -notin $refs) { $body.references = @{ $key = @{ '@odata.type' = '#microsoft.graph.plannerExternalReference'; alias = "Freshservice change CHN-$ChangeId"; type = 'Other' } } }
                $desc = "$($d.description)"
                if ($desc -notmatch [regex]::Escape("/a/changes/$ChangeId")) { $body.description = ($desc.TrimEnd() + "`n`nFreshservice change CHN-${ChangeId}: $url").TrimStart() }
                if ($body.Count) { $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$TaskId/details" -ETag $d.'@odata.etag' -Body $body }
                return $url
            } catch { if ($i -eq 4) { Write-Warning "Couldn't add the link to CHN-$ChangeId on the Planner card: add $url by hand. ($($_.Exception.Message))" } else { Start-Sleep -Seconds (2 * $i) } }
        }
        return $url
    }
    # Every label slot named like 'Change request' counts (the plan can end up with 'Change request' and 'Change Request')
    $crKeys = @($details.categoryDescriptions.Keys | Where-Object { "$($details.categoryDescriptions[$_])".Trim().ToLower() -eq $ChangeLabel.Trim().ToLower() })
    if ($crKeys.Count -gt 1) { Write-Warning "The plan has $($crKeys.Count) labels called '$ChangeLabel' (different capitals). Both count; merge them in Planner when you can." }
    $crKey = $crKeys | Select-Object -First 1
    if (-not $crKey -and -not $Suggest) { throw "The plan has no '$ChangeLabel' label. Run -Mode Setup to add it, then put it on the tasks that need a change." }
    $rowById = @{}; foreach ($r in $rows) { if ($r.PlannerTaskId) { $rowById[$r.PlannerTaskId] = $r } }
    $teamIds = @($TeamEmails | ForEach-Object { try { Get-UserId $_ } catch { $null } } | Where-Object { $_ })
    $today = (Get-Date).Date; $until = $today.AddDays($ChangeDays)
    $ledger = Join-Path $OutFolder 'freshservice-changes.csv'
    $made = @(); $n = 0; $nLab = 0
    $words = 'upgrade|migrat|decommission|retire|replace|install|deploy|implement|patch|firewall|switch|cut-?over|move|rebuild|renew.*cert|certificate|failover|restore test|power|DNS|network|enable|disable|rollout|roll out'
    foreach ($t in (Get-AllPages "v1.0/planner/plans/$PlanId/tasks")) {
        if ($t.percentComplete -ge 100) { continue }
        $isTeam = ($t.title -match '^W\d{3,4}\b') -or ((@($t.assignments.Keys) | Where-Object { $_ -in $teamIds }).Count -gt 0)
        if (-not $isTeam) { continue }
        $st = if ($t.startDateTime) { ([datetime]$t.startDateTime).Date } else { $null }
        $du = if ($t.dueDateTime) { ([datetime]$t.dueDateTime).Date } else { $null }
        $when = if ($st) { $st } else { $du }
        if (-not $when -or $when -gt $until -or ($du -and $du -lt $today)) { continue }
        # Only tasks someone has labelled 'Change request' in Planner get a change (the label name isn't case-sensitive)
        $labelled = [bool]($t.appliedCategories -and @($crKeys | Where-Object { $t.appliedCategories[$_] }).Count)
        if ($Only -and -not @($Only | Where-Object { $t.title -like $_ }).Count) { continue }
        $ex = Get-ExistingChange $t.title
        if ($Suggest) {
            if ($ex) { Write-Host ("Already raised: {0}  ->  CHN-{1} ({2})" -f $t.title, $ex.Id, $ex.StatusName) }
            elseif (-not $labelled -and $t.title -match $words) { Write-Host ("Candidate: {0}  (starts {1:d MMM})" -f $t.title, $when) }
            continue
        }
        if ($labelled) { $nLab++ }
        if (-not $labelled) { continue }
        $det = Invoke-Graph -Uri "v1.0/planner/tasks/$($t.id)/details"
        $have = @($det.references.Keys | Where-Object { ([uri]::UnescapeDataString($_)) -match '/a/changes/\d+' })
        if ($have -or $ex) {
            # Already has a change: make sure the card shows it (Notes line and attachment link), then move on
            $ids = @($have | ForEach-Object { if (([uri]::UnescapeDataString($_)) -match '/a/changes/(\d+)') { [long]$Matches[1] } })
            if (-not $ids -and $ex) { $ids = @([long]$ex.Id) }
            $needs = @($ids | Where-Object { "$($det.description)" -notmatch "/a/changes/$_\b" })
            if (-not $needs) { Write-Host "Already linked: $($t.title)"; continue }
            if ($PSCmdlet.ShouldProcess($t.title, "Show CHN-$($needs -join ', CHN-') on the Planner card")) {
                foreach ($cid in $needs) { $null = Add-ChangeLink $t.id $cid }
                Write-Host "Linked on the card: $($t.title)  ->  CHN-$($needs -join ', CHN-')"
            }
            continue
        }
        if ($ex) {
            if ($PSCmdlet.ShouldProcess($t.title, "Link the existing change CHN-$($ex.Id) ($($ex.StatusName)) to the Planner card instead of creating one")) {
                $url = Add-ChangeLink $t.id $ex.Id
                Write-Host "Linked existing CHN-$($ex.Id) ($($ex.StatusName)): $($t.title)"
                $made += [pscustomobject]@{ Created = (Get-Date).ToString('yyyy-MM-dd'); ID = (($t.title -split ' ')[0]); Task = $t.title; PlannerTaskId = $t.id; Change = "CHN-$($ex.Id) (existing)"; Url = $url; Start = $when.ToString('yyyy-MM-dd'); Owner = '' }
            }
            continue
        }
        $r = $rowById[$t.id]
        $ownerEmail = if ($r -and $r.'Assign to') { ("$($r.'Assign to')" -split ';')[0] } else { $null }
        if (-not $ownerEmail -and $t.assignments.Count) {
            try { $u = Invoke-Graph -Uri "v1.0/users/$(@($t.assignments.Keys)[0])`?`$select=mail"; $ownerEmail = $u.mail } catch { }
        }
        $agentId = if ($ownerEmail) { Get-FsAgentId $ownerEmail } else { $null }
        # A change window can't start in the past: work already under way gets a window from tomorrow
        if ($when -le $today) { $when = $today.AddDays(1) }
        $endDay = if ($du -and $du -ge $when) { $du } else { $when }
        $ps = $when.AddHours(9).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $pe = $endDay.AddHours(17).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $pr = [int]$t.priority; $fsPri = if ($pr -le 1) { 4 } elseif ($pr -le 4) { 3 } elseif ($pr -le 7) { 2 } else { 1 }
        $notes = [Net.WebUtility]::HtmlEncode("$($det.description)".Trim()) -replace "`r?`n", '<br>'
        $subject = $t.title.Trim(); if ($subject.Length -gt 250) { $subject = $subject.Substring(0, 250) }
        $body = @{
            subject = $subject; requester_id = $requesterId; status = 1; priority = $fsPri
            impact = $Impact; risk = $Risk; change_type = $ChangeType
            planned_start_date = $ps; planned_end_date = $pe
            description = "<p><b>From the IT Operations work plan.</b> Planner task: $([Net.WebUtility]::HtmlEncode($subject)) (task ID $($t.id), plan '$($plan.title)').</p><p>$notes</p><p>Draft created automatically: complete the impact, rollout and backout plans and check the planned window before submitting for approval.</p>"
            planning_fields = @{
                reason_for_change = @{ description = "Planned work: $subject. See the description for the plan notes." }
                change_impact     = @{ description = 'To complete: services and users affected, expected downtime, communication needed.' }
                rollout_plan      = @{ description = 'To complete: step-by-step implementation, who does what, and how success is checked.' }
                backout_plan      = @{ description = 'To complete: how to roll back, and the point at which we decide to.' }
            }
        }
        if ($agentId) { $body.agent_id = $agentId }
        $grp = $GroupId
        if (-not $grp) {
            $names = @($t.appliedCategories.Keys | Where-Object { $t.appliedCategories[$_] } | ForEach-Object { $details.categoryDescriptions[$_] })
            foreach ($lab in 'Security', 'Platforms & DevOps', 'Cyber Action Plan') { if (-not $grp -and $lab -in $names) { $grp = $GroupByLabel[$lab] } }
            if (-not $grp) { $grp = $DefaultGroupId }
        }
        # Freshservice only accepts an agent who is a member of the group: if the owner isn't in the
        # preferred group, use another team group they are in; failing that, keep the group and leave it unassigned
        if ($agentId -and -not $GroupId) {
            if ($null -eq $script:grpMembers) {
                $script:grpMembers = @{}; $script:grpNames = @{}
                $wsq2 = if ($WorkspaceId) { "&workspace_id=$WorkspaceId" } else { '' }
                foreach ($g in @((Invoke-Fs -Uri "groups?per_page=100$wsq2").groups)) {
                    $script:grpNames[[long]$g.id] = $g.name
                    $script:grpMembers[[long]$g.id] = @(@($g.members) + @($g.leaders) | Where-Object { $_ } | ForEach-Object { [long]$_ })
                }
            }
            $inGrp = { param($gid) $script:grpMembers.ContainsKey([long]$gid) -and ([long]$agentId -in $script:grpMembers[[long]$gid]) }
            if (-not (& $inGrp $grp)) {
                $alt = @(@($GroupByLabel.Values) + $DefaultGroupId + 17000379797 | Select-Object -Unique | Where-Object { & $inGrp $_ })
                if ($alt) { $grp = $alt[0] } else { Write-Warning "$ownerEmail isn't in any team group in Freshservice; the change for '$($t.title)' goes to the group unassigned."; $body.Remove('agent_id'); $agentId = $null }
            }
        }
        if ($grp) { $body.group_id = $grp }
        $grpName = if ($script:grpNames -and $script:grpNames.ContainsKey([long]$grp)) { $script:grpNames[[long]$grp] } else { @{ 17000379795 = 'IT Security'; 17000379796 = 'DevOps Team'; 17000379790 = 'Systems' }[[long]$grp] }
        if ($WorkspaceId) { $body.workspace_id = $WorkspaceId }
        if (-not $PSCmdlet.ShouldProcess($subject, ("Create a Freshservice change ({0:d MMM} to {1:d MMM}, owner {2}, group {3})" -f $when, $endDay, $(if ($ownerEmail) { $ownerEmail } else { 'unassigned' }), $(if ($grpName) { $grpName } else { $grp })))) { continue }
        try {
            try { $chg = (Invoke-Fs -Method POST -Uri 'changes' -Body $body).change }
            catch {
                if ("$_" -notmatch 'planning_fields') { throw }
                $body.Remove('planning_fields'); $chg = (Invoke-Fs -Method POST -Uri 'changes' -Body $body).change
            }
            $url = Add-ChangeLink $t.id $chg.id
            if ($subject -match '^(W\d{3,4})\b') { $existing[$Matches[1]] = @([pscustomobject]@{ Id = $chg.id; Status = 1; StatusName = 'Open'; Subject = $subject; Created = (Get-Date).ToString('o') }) }
            Write-Host "Created CHN-$($chg.id): $subject  ->  $url"; $n++
            $made += [pscustomobject]@{ Created = (Get-Date).ToString('yyyy-MM-dd'); ID = (($subject -split ' ')[0]); Task = $subject; PlannerTaskId = $t.id; Change = "CHN-$($chg.id)"; Url = $url; Start = $when.ToString('yyyy-MM-dd'); Owner = $ownerEmail }
        } catch { Write-Warning "Could not create a change for '$subject': $_" }
        Start-Sleep -Milliseconds 500
    }
    if ($made) { $made | Export-Csv -Path $ledger -NoTypeInformation -Encoding UTF8 -Append -WhatIf:$false; Write-Host "Logged to $ledger" }
    if (-not $Suggest) {
        if (-not $nLab) { Write-Host "No open tasks starting by $($until.ToString('d MMM yyyy')) have the '$ChangeLabel' label yet. Add the label in Planner first: the script only raises changes for labelled tasks." }
        Write-Host "Done. $nLab labelled task(s) in the window; created $n change(s)." }
    else { Write-Host "Add the '$ChangeLabel' label in Planner to any candidate that needs a change, then run -Mode Changes." }
    return
}

# ---------------------------------------------------------------- DevOps (Planner -> Azure DevOps board, one way)
# Copies every W-numbered Planner task labelled 'Platforms & DevOps' to the Azure DevOps board so the dev team can
# see what Infrastructure is doing. Planner stays the source of truth: titles, owner, status, dates and blocked state
# flow to DevOps; nothing flows back. Work items are tagged 'Planner' and their W number, which is how they are
# matched on later runs, so they are never duplicated. A finished task moves its work item to Done; a task that loses
# the label is left as it is in DevOps (tagged 'Not in Planner sync') rather than deleted.
if ($Mode -eq 'DevOps') {
    if (-not $AdoOrg -or -not $AdoProject) { throw 'Add -AdoOrg (for example cabi) and -AdoProject (the project name).' }
    $adoBase = "https://dev.azure.com/$AdoOrg/$([uri]::EscapeDataString($AdoProject))/_apis"
    # sign-in: managed identity in Azure Automation, otherwise a personal access token saved once per PC
    if ($UseManagedIdentity -and $env:IDENTITY_ENDPOINT) {
        $tok = Invoke-RestMethod -Uri "$($env:IDENTITY_ENDPOINT)?resource=499b84ac-1321-427f-aa17-267ca6975798&api-version=2019-08-01" -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
        $adoAuth = @{ Authorization = "Bearer $($tok.access_token)" }
    } else {
        $patFile = Join-Path $env:APPDATA 'CabiWorkPlan\ado-pat.xml'
        if (-not $AdoPat) {
            if (Test-Path $patFile) { $sec = Import-Clixml $patFile }
            else {
                $sec = Read-Host 'Azure DevOps personal access token (Work Items: Read & write)' -AsSecureString
                $null = New-Item -ItemType Directory -Force -Path (Split-Path $patFile) -WhatIf:$false
                $sec | Export-Clixml $patFile -WhatIf:$false
            }
            $AdoPat = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        }
        $adoAuth = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$AdoPat")) }
    }
    function Invoke-Ado([string] $Method = 'GET', [string] $Uri, $Body, [string] $ContentType = 'application/json') {
        for ($i = 1; $i -le 5; $i++) {
            try {
                $req = @{ Method = $Method; Uri = $(if ($Uri -match '^https://') { $Uri } else { "$adoBase/$Uri" }); Headers = $adoAuth; ContentType = $ContentType }
                if ($null -ne $Body) { $req.Body = ConvertTo-Json -InputObject $Body -Depth 8 }
                return Invoke-RestMethod @req
            } catch {
                $code = $_.Exception.Response.StatusCode.value__
                if ($code -eq 429 -and $i -lt 5) { Start-Sleep -Seconds (10 * $i); continue }
                $msg = $_.ErrorDetails.Message; if (-not $msg) { $msg = $_.Exception.Message }
                throw "Azure DevOps $Method $Uri failed ($code): $msg"
            }
        }
    }
    # work item type: the board's backlog item for this project's process, unless set
    $types = @((Invoke-Ado -Uri 'wit/workitemtypes?api-version=7.1').value.name)
    if (-not $AdoWorkItemType) { $AdoWorkItemType = @('User Story', 'Product Backlog Item', 'Issue', 'Requirement') | Where-Object { $_ -in $types } | Select-Object -First 1 }
    if ($AdoWorkItemType -notin $types) { throw "No work item type '$AdoWorkItemType' in $AdoProject (it has: $($types -join ', '))." }
    $states = @((Invoke-Ado -Uri "wit/workitemtypes/$([uri]::EscapeDataString($AdoWorkItemType))/states?api-version=7.1").value)
    $stateFor = @{}
    foreach ($cat in 'Proposed', 'InProgress', 'Completed') { $stateFor[$cat] = @($states | Where-Object { $_.category -eq $cat })[0].name }
    Write-Host "Azure DevOps: $AdoOrg / $AdoProject, $AdoWorkItemType ($($stateFor.Proposed) / $($stateFor.InProgress) / $($stateFor.Completed))"
    # existing synced items
    $wiql = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = @project AND [System.Tags] CONTAINS '$AdoTag'"
    $ids = @((Invoke-Ado -Method POST -Uri 'wit/wiql?api-version=7.1' -Body @{ query = $wiql }).workItems.id)
    $byW = @{}
    for ($i = 0; $i -lt $ids.Count; $i += 200) {
        $chunk = $ids[$i..([Math]::Min($i + 199, $ids.Count - 1))] -join ','
        foreach ($wi in (Invoke-Ado -Uri "wit/workitems?ids=$chunk&fields=System.Id,System.Title,System.State,System.Tags,System.AssignedTo,System.Description&api-version=7.1").value) {
            $wt = @("$($wi.fields.'System.Tags')" -split ';\s*' | Where-Object { $_ -match '^W\d{3,4}$' })[0]
            if (-not $wt -and "$($wi.fields.'System.Title')" -match '^(W\d{3,4})\b') { $wt = $Matches[1] }
            if ($wt) { $byW[$wt] = $wi }
        }
    }
    $labKey = $LabelMap[$AdoLabel.ToLower()]
    if (-not $labKey) { throw "The plan has no '$AdoLabel' label." }
    $rowById = @{}; foreach ($r in $rows) { if ($r.PlannerTaskId) { $rowById[$r.PlannerTaskId] = $r } }
    $bucketName = @{}; foreach ($k in $buckets.Keys) { $bucketName[$buckets[$k]] = $k }
    $mailOf = @{}
    function Get-Mail([string] $Id) { if (-not $mailOf.ContainsKey($Id)) { try { $mailOf[$Id] = (Invoke-Graph -Uri "v1.0/users/$Id`?`$select=mail,displayName") } catch { $mailOf[$Id] = $null } }; $mailOf[$Id] }
    $plain = { param($h) ([regex]::Replace("$h", '<[^>]+>', ' ') -replace '&nbsp;', ' ' -replace '\s+', ' ').Trim() }
    $seen = @{}; $nNew = 0; $nUpd = 0; $nSkip = 0
    foreach ($t in (Get-AllPages "v1.0/planner/plans/$PlanId/tasks")) {
        if ($t.title -notmatch '^(W\d{3,4})\s+(.*)$' -or -not ($t.appliedCategories -and $t.appliedCategories[$labKey])) { continue }
        $w = $Matches[1]; $seen[$w] = $true
        $ex = $byW[$w]
        $done = $t.percentComplete -ge 100
        if ($done -and -not $ex) { continue }   # finished before it was ever synced: nothing to show
        $blocked = "$($bucketName[$t.bucketId])" -like 'Blocked*'
        $cat = if ($done) { 'Completed' } elseif ($t.percentComplete -gt 0 -or $blocked) { 'InProgress' } else { 'Proposed' }
        $people = @($t.assignments.Keys | ForEach-Object { Get-Mail $_ } | Where-Object { $_ })
        $r = $rowById[$t.id]
        $owner = if ($r -and $r.'Assign to') { ("$($r.'Assign to')" -split ';')[0].Trim() } elseif ($people) { $people[0].mail } else { $null }
        $d = { param($v) if ($v) { ([datetime]$v).ToUniversalTime().ToString('d MMM yyyy') } else { 'not set' } }
        $desc = "<p><b>From the IT Infrastructure plan in Microsoft Planner ($w).</b> Planner is the source of truth: please ask the owner, or comment here, rather than editing this item.</p>" +
                "<p>Status: $(if ($blocked) { 'Blocked / waiting' } elseif ($done) { 'Done' } elseif ($t.percentComplete -gt 0) { 'In progress' } else { 'Not started' })<br>" +
                "Start: $(& $d $t.startDateTime) &middot; Due: $(& $d $t.dueDateTime)<br>" +
                "People: $([Net.WebUtility]::HtmlEncode((@($people | ForEach-Object { $_.displayName }) -join ', ')))</p>"
        $tags = @($AdoTag, $w) + $(if ($blocked) { 'Blocked' } else { @() }) + @($AdoExtraTags)
        $want = [ordered]@{ 'System.Title' = $t.title.Trim(); 'System.State' = $stateFor[$cat]; 'System.Description' = $desc; 'System.Tags' = ($tags | Where-Object { $_ } | Select-Object -Unique) -join '; ' }
        if ($owner) { $want['System.AssignedTo'] = $owner }
        if (-not $ex) {
            $want['System.AreaPath'] = $(if ($AdoAreaPath) { $AdoAreaPath } else { $AdoProject })
            $ops = @($want.Keys | Where-Object { $_ -ne 'System.State' } | ForEach-Object { @{ op = 'add'; path = "/fields/$_"; value = $want[$_] } })
            if (-not $PSCmdlet.ShouldProcess($t.title, "Create $AdoWorkItemType in Azure DevOps")) { continue }
            try { $new = Invoke-Ado -Method POST -Uri "wit/workitems/`$$([uri]::EscapeDataString($AdoWorkItemType))?api-version=7.1" -Body $ops -ContentType 'application/json-patch+json' }
            catch {
                if ("$_" -notmatch 'AssignedTo|identity') { throw }
                Write-Warning "$owner isn't a user in Azure DevOps; $w is created unassigned."
                $new = Invoke-Ado -Method POST -Uri "wit/workitems/`$$([uri]::EscapeDataString($AdoWorkItemType))?api-version=7.1" -Body @($ops | Where-Object { $_.path -ne '/fields/System.AssignedTo' }) -ContentType 'application/json-patch+json'
            }
            if ($cat -ne 'Proposed') {   # new items start in the first state; move them on in a second step
                try { $null = Invoke-Ado -Method PATCH -Uri "wit/workitems/$($new.id)?api-version=7.1" -Body @(@{ op = 'add'; path = '/fields/System.State'; value = $stateFor[$cat] }) -ContentType 'application/json-patch+json' }
                catch { Write-Warning "Created #$($new.id) but couldn't set its state to $($stateFor[$cat]): $($_.Exception.Message)" }
            }
            Write-Host "Created DevOps #$($new.id): $($t.title)"; $nNew++
            # show the link on the Planner card
            try {
                $url = "https://dev.azure.com/$AdoOrg/$([uri]::EscapeDataString($AdoProject))/_workitems/edit/$($new.id)"
                $key = $url -replace '%', '%25' -replace '\.', '%2E' -replace ':', '%3A' -replace '@', '%40' -replace '#', '%23'
                $det = Invoke-Graph -Uri "v1.0/planner/tasks/$($t.id)/details"
                $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)/details" -ETag $det.'@odata.etag' -Body @{ references = @{ $key = @{ '@odata.type' = '#microsoft.graph.plannerExternalReference'; alias = "Azure DevOps #$($new.id)"; type = 'Other' } } }
            } catch { Write-Warning "Couldn't add the DevOps link to the Planner card for $w." }
        } else {
            $f = $ex.fields
            $ops = @()
            foreach ($k in $want.Keys) {
                $cur = switch ($k) { 'System.AssignedTo' { "$($f.'System.AssignedTo'.uniqueName)" } 'System.Description' { & $plain $f.$k } default { "$($f.$k)" } }
                $new = if ($k -eq 'System.Description') { & $plain $want[$k] } else { "$($want[$k])" }
                if ($k -eq 'System.Tags') { $cur = (@($cur -split ';\s*' | Where-Object { $_ -and $_ -ne 'Not in Planner sync' }) | Sort-Object) -join ';'; $new = (@($new -split ';\s*' | Where-Object { $_ }) | Sort-Object) -join ';' }
                if ($cur -ine $new) { $ops += @{ op = 'add'; path = "/fields/$k"; value = $want[$k] } }
            }
            if (-not $ops) { $nSkip++; continue }
            if ($PSCmdlet.ShouldProcess("#$($ex.id) $($t.title)", "Update in Azure DevOps ($((@($ops | ForEach-Object { $_.path -replace '/fields/System\.', '' })) -join ', '))")) {
                try { $null = Invoke-Ado -Method PATCH -Uri "wit/workitems/$($ex.id)?api-version=7.1" -Body $ops -ContentType 'application/json-patch+json' }
                catch {
                    if ("$_" -notmatch 'AssignedTo|identity') { throw }
                    $null = Invoke-Ado -Method PATCH -Uri "wit/workitems/$($ex.id)?api-version=7.1" -Body @($ops | Where-Object { $_.path -ne '/fields/System.AssignedTo' }) -ContentType 'application/json-patch+json'
                }
                Write-Host "Updated DevOps #$($ex.id): $($t.title)"; $nUpd++
            }
        }
    }
    # items whose task lost the label (or was deleted): leave them, but tag them so the dev team knows
    foreach ($w in $byW.Keys) {
        if ($seen.ContainsKey($w)) { continue }
        $ex = $byW[$w]; $tg = "$($ex.fields.'System.Tags')"
        if ($tg -match 'Not in Planner sync' -or "$($ex.fields.'System.State')" -eq $stateFor.Completed) { continue }
        if ($PSCmdlet.ShouldProcess("#$($ex.id) $w", "Tag 'Not in Planner sync'")) {
            $null = Invoke-Ado -Method PATCH -Uri "wit/workitems/$($ex.id)?api-version=7.1" -Body @(@{ op = 'add'; path = '/fields/System.Tags'; value = "$tg; Not in Planner sync" }) -ContentType 'application/json-patch+json'
        }
    }
    Write-Host "DevOps: $nNew created, $nUpd updated, $nSkip unchanged."
    return
}

# ---------------------------------------------------------------- Agenda (Monday DevOps meeting)
# Builds "DevOps meeting agenda <date>.docx" in Team Planning / Team Meetings / <year> from planner-latest.csv and
# freshservice-changes-latest.csv (run Pull first, or use -Weekly with -Modes Pull,Agenda):
#   tasks labelled 'Platforms & DevOps' or 'AppDS' (-AgendaLabels), changes linked to them or in the DevOps Team group,
#   and, when -AdoOrg / -AdoProject are set, the development team's open items on the Azure DevOps board.
function New-SimpleDocx([string] $Path, [array] $Blocks) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $x = { param($s) [Security.SecurityElement]::Escape("$s") }
    $rels = [System.Collections.Generic.List[string]]::new(); $rid = 10
    $run = { param($text, $b, $sz, $color) "<w:r><w:rPr>$(if ($b) { '<w:b/>' })$(if ($color) { "<w:color w:val='$color'/>" })$(if ($sz) { "<w:sz w:val='$sz'/>" })</w:rPr><w:t xml:space='preserve'>$(& $x $text)</w:t></w:r>" }
    $link = { param($text, $url) $script:rid++; $id = "rId$($script:rid)"; $rels.Add("<Relationship Id='$id' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink' Target='$(& $x $url)' TargetMode='External'/>"); "<w:hyperlink r:id='$id'><w:r><w:rPr><w:color w:val='2F6FA8'/><w:u w:val='single'/></w:rPr><w:t xml:space='preserve'>$(& $x $text)</w:t></w:r></w:hyperlink>" }
    $script:rid = $rid
    $body = foreach ($bk in $Blocks) {
        switch ($bk.t) {
            'title' { "<w:p><w:pPr><w:spacing w:after='60'/></w:pPr>$(& $run $bk.text $true 36 '13232E')</w:p>" }
            'sub' { "<w:p><w:pPr><w:spacing w:after='240'/></w:pPr>$(& $run $bk.text $false 20 '56656F')</w:p>" }
            'h' { "<w:p><w:pPr><w:keepNext/><w:spacing w:before='280' w:after='80'/></w:pPr>$(& $run $bk.text $true 26 '0E7C6B')</w:p>" }
            'p' { "<w:p><w:pPr><w:spacing w:after='80'/></w:pPr>$(& $run $bk.text $false 20 $bk.color)</w:p>" }
            'b' { "<w:p><w:pPr><w:ind w:left='360' w:hanging='240'/><w:spacing w:after='40'/></w:pPr>$(& $run "•  $($bk.text)" $false 20 $bk.color)$(if ($bk.url) { & $run ' ' $false 20 $null; & $link $bk.urlText $bk.url })</w:p>" }
            'table' {
                # wide columns for the words, narrow ones for dates, flags and links
                $wt = @{ Task = 4; Subject = 4; Item = 4; Who = 2.2; Agent = 1.6; Status = 1.3; State = 1.2; Type = 1.2; Window = 1.6; Due = 1; Flag = 1.2; Link = 0.8; Change = 1 }
                $sum = ($bk.cols | ForEach-Object { if ($wt.ContainsKey($_)) { $wt[$_] } else { 1.5 } } | Measure-Object -Sum).Sum
                $cw = @{}; foreach ($c in $bk.cols) { $cw[$c] = [int](9600 * $(if ($wt.ContainsKey($c)) { $wt[$c] } else { 1.5 }) / $sum) }
                $hdr = '<w:tr>' + (($bk.cols | ForEach-Object { $w = $cw[$_]; "<w:tc><w:tcPr><w:tcW w:w='$w' w:type='dxa'/><w:shd w:val='clear' w:color='auto' w:fill='13232E'/></w:tcPr><w:p>$(& $run $_ $true 18 'FFFFFF')</w:p></w:tc>" }) -join '') + '</w:tr>'
                $trs = foreach ($r in $bk.rows) {
                    '<w:tr>' + (($bk.cols | ForEach-Object {
                        $v = $r.$_; $w = $cw[$_]; $fill = if ($_ -eq 'Flag' -and $v -match 'Overdue|Blocked') { 'F8D7DA' } elseif ($_ -eq 'Flag' -and $v) { 'FFF2CC' } else { $null }
                        $cell = if ($_ -eq 'Link' -and $v) { & $link 'Open' $v } else { & $run $v $false 18 $null }
                        "<w:tc><w:tcPr><w:tcW w:w='$w' w:type='dxa'/>$(if ($fill) { "<w:shd w:val='clear' w:color='auto' w:fill='$fill'/>" })</w:tcPr><w:p>$cell</w:p></w:tc>" }) -join '') + '</w:tr>'
                }
                "<w:tbl><w:tblPr><w:tblW w:w='9600' w:type='dxa'/><w:tblLayout w:type='fixed'/><w:tblBorders><w:top w:val='single' w:sz='4' w:color='D5DDDF'/><w:bottom w:val='single' w:sz='4' w:color='D5DDDF'/><w:insideH w:val='single' w:sz='4' w:color='D5DDDF'/></w:tblBorders><w:tblCellMar><w:left w:w='80' w:type='dxa'/><w:right w:w='80' w:type='dxa'/></w:tblCellMar></w:tblPr>$hdr$($trs -join '')</w:tbl><w:p/>"
            }
        }
    }
    $doc = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?><w:document xmlns:w='http://schemas.openxmlformats.org/wordprocessingml/2006/main' xmlns:r='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><w:body>$($body -join '')<w:sectPr><w:pgSz w:w='11906' w:h='16838'/><w:pgMar w:top='1134' w:right='1134' w:bottom='1134' w:left='1134' w:header='567' w:footer='567' w:gutter='0'/></w:sectPr></w:body></w:document>"
    $files = [ordered]@{
        '[Content_Types].xml' = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?><Types xmlns='http://schemas.openxmlformats.org/package/2006/content-types'><Default Extension='rels' ContentType='application/vnd.openxmlformats-package.relationships+xml'/><Default Extension='xml' ContentType='application/xml'/><Override PartName='/word/document.xml' ContentType='application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml'/><Override PartName='/word/styles.xml' ContentType='application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml'/></Types>"
        '_rels/.rels' = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?><Relationships xmlns='http://schemas.openxmlformats.org/package/2006/relationships'><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument' Target='word/document.xml'/></Relationships>"
        'word/_rels/document.xml.rels' = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?><Relationships xmlns='http://schemas.openxmlformats.org/package/2006/relationships'><Relationship Id='rId1' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles' Target='styles.xml'/>$($rels -join '')</Relationships>"
        'word/styles.xml' = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?><w:styles xmlns:w='http://schemas.openxmlformats.org/wordprocessingml/2006/main'><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii='Arial' w:hAnsi='Arial' w:cs='Arial'/><w:sz w:val='20'/></w:rPr></w:rPrDefault></w:docDefaults><w:style w:type='paragraph' w:default='1' w:styleId='Normal'><w:name w:val='Normal'/></w:style></w:styles>"
        'word/document.xml' = $doc
    }
    if (Test-Path $Path) { Remove-Item $Path -WhatIf:$false }
    $zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
    try { foreach ($k in $files.Keys) { $e = $zip.CreateEntry($k); $sw = [IO.StreamWriter]::new($e.Open(), [Text.UTF8Encoding]::new($false)); $sw.Write($files[$k]); $sw.Close() } } finally { $zip.Dispose() }
}

# ---- Word helpers: fill a .docx template ({{TOKEN}} values and {{BLOCK:NAME}} paragraphs) with generated content
$script:WX = @{ Navy = '13232E'; Teal = '0E7C6B'; Grey = '56656F'; Rule = 'C9D3D6'; Tint = 'EEF4F4'; Red = 'F8D7DA'; Amber = 'FFF2CC'; Blue = 'DCE8F5'; Green = 'E2F0D9' }
function ConvertTo-WEsc([string] $s) { [Security.SecurityElement]::Escape("$s") }
function New-WRun([string] $Text, [switch] $Bold, [int] $Size = 20, [string] $Color, [switch] $Italic) {
    "<w:r><w:rPr><w:rFonts w:ascii='Arial' w:hAnsi='Arial' w:cs='Arial'/>$(if ($Bold) { '<w:b/>' })$(if ($Italic) { '<w:i/>' })$(if ($Color) { "<w:color w:val='$Color'/>" })<w:sz w:val='$Size'/></w:rPr><w:t xml:space='preserve'>$(ConvertTo-WEsc $Text)</w:t></w:r>"
}
function New-WPara([string] $Text, [switch] $Bold, [int] $Size = 20, [string] $Color, [switch] $Italic, [int] $Before = 0, [int] $After = 80, [switch] $KeepNext) {
    "<w:p><w:pPr>$(if ($KeepNext) { '<w:keepNext/>' })<w:spacing w:before='$Before' w:after='$After'/></w:pPr>$(New-WRun $Text -Bold:$Bold -Size $Size -Color $Color -Italic:$Italic)</w:p>"
}
function New-WLink([string] $Text, [string] $Url) {
    $script:WRid++; $id = "rIdW$($script:WRid)"
    $script:WRels.Add("<Relationship Id='$id' Type='http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink' Target='$(ConvertTo-WEsc $Url)' TargetMode='External'/>")
    "<w:hyperlink r:id='$id'><w:r><w:rPr><w:rFonts w:ascii='Arial' w:hAnsi='Arial'/><w:color w:val='2F6FA8'/><w:u w:val='single'/><w:sz w:val='18'/></w:rPr><w:t xml:space='preserve'>$(ConvertTo-WEsc $Text)</w:t></w:r></w:hyperlink>"
}
# $Cols: @(@{ n = 'Task'; w = 4000 }, ...) widths in twips summing to 9638; $Rows: objects with those properties.
# A row's _fill property tints the whole row; a cell value of @{ link = url; text = 'Open' } becomes a hyperlink.
function New-WTable([array] $Cols, [array] $Rows, [string] $FlagCol) {
    $tw = ($Cols | Measure-Object -Property w -Sum).Sum
    $b = "<w:tblBorders><w:top w:val='single' w:sz='4' w:color='$($WX.Rule)'/><w:bottom w:val='single' w:sz='4' w:color='$($WX.Rule)'/><w:insideH w:val='single' w:sz='4' w:color='$($WX.Rule)'/></w:tblBorders>"
    $grid = '<w:tblGrid>' + (($Cols | ForEach-Object { "<w:gridCol w:w='$($_.w)'/>" }) -join '') + '</w:tblGrid>'
    $cellX = { param($w, $inner, $fill) "<w:tc><w:tcPr><w:tcW w:w='$w' w:type='dxa'/>$(if ($fill) { "<w:shd w:val='clear' w:color='auto' w:fill='$fill'/>" })<w:vAlign w:val='center'/></w:tcPr><w:p><w:pPr><w:spacing w:before='0' w:after='0'/></w:pPr>$inner</w:p></w:tc>" }
    $hdr = "<w:tr><w:trPr><w:tblHeader/></w:trPr>" + (($Cols | ForEach-Object { & $cellX $_.w (New-WRun $_.n -Bold -Size 18 -Color 'FFFFFF') $WX.Navy }) -join '') + '</w:tr>'
    $body = foreach ($r in $Rows) {
        '<w:tr><w:trPr><w:cantSplit/></w:trPr>' + (($Cols | ForEach-Object {
            $v = $r.($_.n); $fill = $r._fill
            if ($FlagCol -and $_.n -eq $FlagCol -and $v) { $fill = switch -Regex ("$v") { '^None$' { $null } 'Overdue|Blocked|Outage' { $WX.Red } 'progress|^Low' { $WX.Blue } 'Closed|Done' { $WX.Green } default { $WX.Amber } } }
            $inner = if ($v -is [hashtable] -and $v.link) { New-WLink $v.text $v.link } else { New-WRun "$v" -Size 18 -Bold:($_.bold -eq $true) }
            & $cellX $_.w $inner $fill }) -join '') + '</w:tr>'
    }
    "<w:tbl><w:tblPr><w:tblW w:w='$tw' w:type='dxa'/><w:tblLayout w:type='fixed'/>$b<w:tblCellMar><w:top w:w='50' w:type='dxa'/><w:left w:w='90' w:type='dxa'/><w:bottom w:w='50' w:type='dxa'/><w:right w:w='90' w:type='dxa'/></w:tblCellMar></w:tblPr>$grid$hdr$($body -join '')</w:tbl><w:p><w:pPr><w:spacing w:before='0' w:after='60'/></w:pPr></w:p>"
}
function Invoke-DocxTemplate([string] $Template, [string] $OutPath, [hashtable] $Values, [hashtable] $Blocks) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    Copy-Item $Template $OutPath -Force -WhatIf:$false
    $zip = [IO.Compression.ZipFile]::Open($OutPath, 'Update')
    try {
        $read = { param($n) $e = $zip.GetEntry($n); if (-not $e) { return $null }; $sr = [IO.StreamReader]::new($e.Open()); $x = $sr.ReadToEnd(); $sr.Close(); $x }
        $write = { param($n, $x) $old = $zip.GetEntry($n); if ($old) { $old.Delete() }; $e = $zip.CreateEntry($n); $sw = [IO.StreamWriter]::new($e.Open(), [Text.UTF8Encoding]::new($false)); $sw.Write($x); $sw.Close() }
        $parts = @($zip.Entries | Where-Object { $_.FullName -match '^word/(document|header\d*|footer\d*)\.xml$' } | ForEach-Object FullName)
        foreach ($part in $parts) {
            $xml = & $read $part
            foreach ($k in $Blocks.Keys) {   # the whole paragraph holding {{BLOCK:NAME}} is replaced
                $xml = [regex]::Replace($xml, "<w:p\b(?:(?!<w:p\b)[\s\S])*?\{\{BLOCK:$k\}\}[\s\S]*?</w:p>", [Text.RegularExpressions.MatchEvaluator] { param($m) $Blocks[$k] })
            }
            foreach ($k in $Values.Keys) { $xml = $xml.Replace("{{$k}}", (ConvertTo-WEsc $Values[$k])) }
            & $write $part $xml
        }
        if ($script:WRels.Count) {
            $rels = & $read 'word/_rels/document.xml.rels'
            & $write 'word/_rels/document.xml.rels' ($rels.Replace('</Relationships>', ($script:WRels -join '') + '</Relationships>'))
        }
    } finally { $zip.Dispose() }
}

# ---- Maintenance calendar: activities in the meeting's month, as a Word block for either agenda
function Get-MaintenanceItems([datetime] $Meet, [scriptblock] $Keep) {
    $m0 = [datetime]::new($Meet.Year, $Meet.Month, 1); $m1 = $m0.AddMonths(1).AddDays(-1)
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('maint-' + [guid]::NewGuid().ToString('N') + '.xlsx')
    try {
        if ($UseManagedIdentity -and $spDrive) {
            $enc = (($MaintCalendar -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
            Invoke-MgGraphRequest -Uri "v1.0/drives/$($spDrive.id)/root:/$($enc):/content" -OutputFilePath $tmp
        } else {
            $src = Join-Path (Split-Path $OutFolder -Parent) ($MaintCalendar -replace '/', '\')
            if (-not (Test-Path -LiteralPath $src)) { throw "not found: $src" }
            Copy-Item -LiteralPath $src -Destination $tmp -WhatIf:$false
        }
        Import-Module ImportExcel
        $cal = @(Import-Excel -Path $tmp -WorksheetName 'Calendar')
    } catch {
        Write-Warning "Maintenance calendar not read: $($_.Exception.Message)"
        return [pscustomobject]@{ Items = @(); Month = $m0.ToString('MMMM yyyy'); Error = $_.Exception.Message }
    } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue -WhatIf:$false }
    $toDate = { param($v) if ($null -eq $v -or "$v" -eq '') { $null } elseif ($v -is [datetime]) { $v.Date } elseif ($v -is [double] -or $v -is [int]) { [datetime]::FromOADate([double]$v).Date }
                else { $d = [datetime]::MinValue; if ([datetime]::TryParse("$v", [Globalization.CultureInfo]::GetCultureInfo('en-GB'), [Globalization.DateTimeStyles]::None, [ref]$d)) { $d.Date } else { $null } } }
    $items = @($cal | Where-Object { $_.Ref } | ForEach-Object {
            $s = & $toDate $_.Start; $e = & $toDate $_.End; if (-not $e) { $e = $s }
            [pscustomobject]@{ Src = $_; S = $s; E = $e } } |
        Where-Object { $_.S -and $_.S -le $m1 -and $_.E -ge $m0 -and "$($_.Src.Status)" -notmatch '^(Done|Cancelled)$' -and (& $Keep $_.Src) } | Sort-Object S, { $_.Src.Ref })
    [pscustomobject]@{ Items = $items; Month = $m0.ToString('MMMM yyyy'); Error = $null }
}

function Get-MaintenanceBlock([datetime] $Meet, [scriptblock] $Keep, [string[]] $SkipW = @(), $Found) {
    # $SkipW: W numbers already shown elsewhere on the agenda (their window is shown against the task)
    $res = if ($Found) { $Found } else { Get-MaintenanceItems $Meet $Keep }
    if ($res.Error) { return (New-WPara "The maintenance calendar couldn't be read this week ($MaintCalendar)." -Color $WX.Grey) }
    $month = $res.Month
    $all = @($res.Items)
    $items = @($all | Where-Object { -not ("$($_.Src.'Work plan ID')" -and "$($_.Src.'Work plan ID')" -in $SkipW) })
    $elsewhere = $all.Count - $items.Count
    $also = if ($elsewhere) { " $elsewhere more $(if ($elsewhere -eq 1) { 'is' } else { 'are' }) shown against their tasks above." } else { '' }
    if (-not $all) { return (New-WPara "Nothing in the maintenance calendar for $month." -Color $WX.Grey) }
    if (-not $items) { return (New-WPara "All $($all.Count) maintenance activities for $month are shown against their tasks above." -Color $WX.Grey) }
    $short = { param($t) $x = ("$t" -split ' \(| - ')[0].Trim(); if ($x) { $x } else { '' } }
    $rows = foreach ($i in $items) {
        $r = $i.Src
        $when = if ($i.S -eq $i.E) { $i.S.ToString('d MMM') } else { "$($i.S.ToString('d MMM')) to $($i.E.ToString('d MMM'))" }
        $win = & $short $r.'Maintenance window'
        [pscustomobject]@{ Ref = $r.Ref; Activity = "$($r.Title)$(if ($r.'Work plan ID') { " ($($r.'Work plan ID'))" })"; System = $r.System
            When = "$when$(if ($win) { ', ' + $win.ToLower() })"; Impact = $(if (& $short $r.'Service impact') { & $short $r.'Service impact' } else { 'None' }); Owner = ("$($r.Owner)" -replace ' \(consultancy partner\)', ''); Status = $r.Status }
    }
    $users = @($items | Where-Object { "$($_.Src.'Publish to other teams')" -eq 'Yes' -or (& $short $_.Src.'Service impact') -notin @('', 'None') }).Count
    $cols = @(@{ n = 'Ref'; w = 760 }, @{ n = 'Activity'; w = 2900 }, @{ n = 'System'; w = 1400 }, @{ n = 'When'; w = 1500 }, @{ n = 'Impact'; w = 820 }, @{ n = 'Owner'; w = 1150 }, @{ n = 'Status'; w = 1108 })
    $intro = ("{0} maintenance {1} in {2} from the IT maintenance calendar; {3} {4} users or services." -f $items.Count, $(if ($items.Count -eq 1) { 'activity' } else { 'activities' }), $month, $users, $(if ($users -eq 1) { 'affects' } else { 'affect' })) + $also
    (New-WPara $intro -After 120) +
    (New-WTable $cols @($rows) 'Impact') +
    (New-WPara 'Impact: red planned outage, amber changes how people work, blue brief disruption possible. Full calendar: LifeCycle Management > Maintenance.' -Size 16 -Color $WX.Grey -Italic)
}

if ($Mode -eq 'Agenda') {
    $pf = Join-Path $OutFolder 'planner-latest.csv'; $cf = Join-Path $OutFolder 'freshservice-changes-latest.csv'
    if (-not (Test-Path $pf)) { throw "No planner-latest.csv in ${OutFolder}: run Pull first." }
    $today = (Get-Date).Date
    $meet = $today; while ($meet.DayOfWeek -ne $AgendaMeetingDay) { $meet = $meet.AddDays(1) }
    $dt = { param($s) if ($s) { [datetime]::ParseExact($s.Substring(0, 10), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { $null } }
    $nice = { param($s) if ($s) { (& $dt $s).ToString('d MMM') } else { '' } }
    $ppl = { param($t) (@("$($t.'Assigned To')" -split ';' | Where-Object { $_ -and $_ -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-' -and $_ -notmatch '^[A-Za-z0-9_-]{28}$' }) -join ', ') }
    $all = @(Import-Csv $pf -Encoding UTF8)
    $mine = @($all | Where-Object { $labs = @("$($_.Labels)" -split ';'); @($AgendaLabels | Where-Object { $_ -in $labs }).Count -gt 0 })
    $isAppDS = { param($t) 'AppDS' -in @("$($t.Labels)" -split ';') }
    $row = { param($t) $due = & $dt $t.'Due date'; $blocked = $t.Bucket -like 'Blocked*'
        [pscustomobject][ordered]@{ 'Task' = $t.'Task Name'; 'Who' = (& $ppl $t); 'Due' = (& $nice $t.'Due date')
            'Flag' = $(if ($blocked) { 'Blocked' } elseif ($due -and $due -lt $today) { 'Overdue' } elseif ($due -and $due -le $meet.AddDays(7)) { 'Due this week' } elseif (& $isAppDS $t) { 'AppDS' } else { '' }) } }
    $open = @($mine | Where-Object { $_.Status -ne 'Completed' })
    $closed = @($mine | Where-Object { $_.Status -eq 'Completed' -and $_.'Completed Date' -and (& $dt $_.'Completed Date') -ge $today.AddDays(-7) })
    $inprog = @($open | Where-Object { $_.Status -eq 'In progress' -or $_.Bucket -like 'Blocked*' } | Sort-Object { if ($_.Bucket -like 'Blocked*') { 0 } else { 1 } }, { & $dt $_.'Due date' })
    $next = @($open | Where-Object { $_.Status -ne 'In progress' -and $_.Bucket -notlike 'Blocked*' -and (& $dt $(if ($_.'Start date') { $_.'Start date' } else { $_.'Due date' })) -and
                                    (& $dt $(if ($_.'Start date') { $_.'Start date' } else { $_.'Due date' })) -le $meet.AddDays(14) } | Sort-Object { & $dt $_.'Start date' })
    $appds = @($open | Where-Object { & $isAppDS $_ } | Sort-Object { & $dt $_.'Start date' })
    $wset = @($mine | ForEach-Object { if ($_.'Task Name' -match '^(W\d{3,4})\b') { $Matches[1] } })
    $chg = if (Test-Path $cf) { @(Import-Csv $cf -Encoding UTF8 | Where-Object { ($_.W -and $_.W -in $wset) -or $_.Group -in $AgendaChangeGroups }) } else { @() }
    $chOpen = @($chg | Where-Object { $_.Closed -ne 'Yes' -and $_.'Planned start' -and (& $dt $_.'Planned start') -le $meet.AddDays(14) -and
                                      (& $dt $(if ($_.'Planned end') { $_.'Planned end' } else { $_.'Planned start' })) -ge $today.AddDays(-$StaleChangeDays) } | Sort-Object { & $dt $_.'Planned start' })
    $chDone = @($chg | Where-Object { $_.Closed -eq 'Yes' -and $_.'Closed date' -and (& $dt $_.'Closed date') -ge $today.AddDays(-7) })
    $chRow = { param($c) [pscustomobject][ordered]@{ 'Change' = $c.Change; 'Subject' = $c.Subject; 'Agent' = $c.Agent; 'Status' = $c.Status
        'Window' = "$(& $nice $c.'Planned start')$(if ($c.'Planned end' -and $c.'Planned end' -ne $c.'Planned start') { ' to ' + (& $nice $c.'Planned end') })"
        'Flag' = $(if ((& $dt $c.'Planned start') -lt $today -and $c.Status -notmatch 'progress|implement') { 'Overdue' } else { '' }); 'Link' = $c.Link } }
    # development team's board (optional): open items not created by this sync
    $dev = @()
    if ($AdoOrg -and $AdoProject) {
        try {
            if ($UseManagedIdentity -and $env:IDENTITY_ENDPOINT) {
                $tok = Invoke-RestMethod -Uri "$($env:IDENTITY_ENDPOINT)?resource=499b84ac-1321-427f-aa17-267ca6975798&api-version=2019-08-01" -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
                $ah = @{ Authorization = "Bearer $($tok.access_token)" }
            } else {
                $patFile = Join-Path $env:APPDATA 'CabiWorkPlan\ado-pat.xml'
                if (-not $AdoPat -and (Test-Path $patFile)) { $AdoPat = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR((Import-Clixml $patFile))) }
                $ah = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$AdoPat")) }
            }
            $ab = "https://dev.azure.com/$AdoOrg/$([uri]::EscapeDataString($AdoProject))/_apis"
            $area = if ($AdoAreaPath) { " AND [System.AreaPath] UNDER '$AdoAreaPath'" } else { '' }
            $q = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = @project AND [System.StateCategory] IN ('Proposed','InProgress') AND NOT [System.Tags] CONTAINS '$AdoTag'$area AND [System.WorkItemType] NOT IN ('Epic','Feature','Test Case','Test Suite','Test Plan') AND [System.ChangedDate] >= @Today - 60 ORDER BY [System.ChangedDate] DESC"
            $ids = @((Invoke-RestMethod -Method POST -Uri "$ab/wit/wiql?api-version=7.1&`$top=40" -Headers $ah -ContentType 'application/json' -Body (@{ query = $q } | ConvertTo-Json)).workItems.id)
            if ($ids) {
                $wis = (Invoke-RestMethod -Uri "$ab/wit/workitems?ids=$($ids -join ',')&fields=System.Id,System.Title,System.State,System.AssignedTo,System.WorkItemType&api-version=7.1" -Headers $ah).value
                $dev = @($wis | ForEach-Object { [pscustomobject][ordered]@{ 'Item' = "#$($_.id) $($_.fields.'System.Title')"; 'Type' = $_.fields.'System.WorkItemType'; 'State' = $_.fields.'System.State'
                    'Who' = $_.fields.'System.AssignedTo'.displayName; 'Link' = "https://dev.azure.com/$AdoOrg/$([uri]::EscapeDataString($AdoProject))/_workitems/edit/$($_.id)" } } | Sort-Object State, Who)
            }
        } catch { Write-Warning "Couldn't read the Azure DevOps board: $($_.Exception.Message)" }
    }
    # ---- the Word agenda, filled into the template in Team Planning / Team Meetings / Templates (same look as the ops agenda)
    $tplRel = "$ReportFolder/Templates/$AgendaTemplate"
    $tplLocal = Join-Path $OutFolder 'devops-agenda-template.docx'
    if ($UseManagedIdentity -and $spDrive) {
        $encT = (($tplRel -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        try { Invoke-MgGraphRequest -Uri "v1.0/drives/$($spDrive.id)/root:/$($encT):/content" -OutputFilePath $tplLocal }
        catch { throw "Couldn't download the agenda template $($tplRel): $($_.Exception.Message)" }
    } else {
        $tplLocal = Join-Path $OutFolder (($tplRel -replace '^Team Planning/', '') -replace '/', '\')
        if (-not (Test-Path $tplLocal) -and $PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot $AgendaTemplate))) { $tplLocal = Join-Path $PSScriptRoot $AgendaTemplate }
    }
    if (-not (Test-Path $tplLocal)) { throw "Agenda template not found: put '$AgendaTemplate' in Team Planning\Team Meetings\Templates (or next to this script)." }
    $script:WRels = [System.Collections.Generic.List[string]]::new(); $script:WRid = 0
    # Each W number appears once on the agenda: in progress first, then coming up, then AppDS. Its change request
    # and maintenance window are shown on the same row, so the Change requests and Maintenance sections only list
    # items that are not already on the agenda.
    $wOf = { param($t) if ("$t" -match '^(W\d{3,4})\b') { $Matches[1] } }
    $chByW = @{}
    foreach ($c in @($chg | Where-Object { $_.Closed -ne 'Yes' -and $_.W } | Sort-Object { & $dt $_.'Planned start' })) { if (-not $chByW.ContainsKey($c.W)) { $chByW[$c.W] = $c } }
    $maintKeep = { param($r) "$($r.System)" -match $MaintDevOpsSystems -or ("$($r.'Work plan ID')" -and "$($r.'Work plan ID')" -in $wset) }
    $maint = Get-MaintenanceItems $meet $maintKeep
    $mByW = @{}
    foreach ($i in @($maint.Items)) { $w = "$($i.Src.'Work plan ID')"; if ($w -and -not $mByW.ContainsKey($w)) { $mByW[$w] = $i } }
    $mWhen = { param($i) if ($i.S -eq $i.E) { $i.S.ToString('d MMM') } else { "$($i.S.ToString('d MMM')) to $($i.E.ToString('d MMM'))" } }
    $shown = [System.Collections.Generic.HashSet[string]]::new()
    $take = { param($list) @($list | Where-Object { $w = & $wOf $_.'Task Name'; (-not $w) -or $shown.Add($w) }) }
    $enrich = { param($t, $r)
        $w = & $wOf $t.'Task Name'; $c = $null; $m = $null
        if ($w) { $c = $chByW[$w]; $m = $mByW[$w] }
        $r | Add-Member -NotePropertyName Change -NotePropertyValue $(if ($c) { @{ link = $c.Link; text = "$($c.Change) $($c.Status)" } } else { '' }) -Force
        $r | Add-Member -NotePropertyName Window -NotePropertyValue $(if ($c -and $c.'Planned start') { (& $chRow $c).Window } elseif ($m) { & $mWhen $m } else { '' }) -Force
        $r }
    $ip2 = & $take $inprog; $nx2 = & $take $next; $ap2 = & $take $appds
    $ch2 = @($chOpen | Where-Object { -not $_.W -or -not $shown.Contains($_.W) })
    $taskCols = @(@{ n = 'Flag'; w = 1100 }, @{ n = 'Task'; w = 3388 }, @{ n = 'Who'; w = 1500 }, @{ n = 'Due'; w = 950 }, @{ n = 'Change'; w = 1450 }, @{ n = 'Window'; w = 1250 })
    $none = { param($t) New-WPara $t -Color $WX.Grey }
    $blk = @{}
    $overdue = @($ip2 + $nx2 | Where-Object { (& $row $_).Flag -eq 'Overdue' }).Count
    $blocked = @($ip2 | Where-Object { $_.Bucket -like 'Blocked*' }).Count
    $blk.SUMMARY = New-WPara ("This week: {0} in progress ({1} blocked, {2} overdue), {3} starting in the next two weeks, {4} other AppDS tasks, {5} open change requests, {6} done since last week. Each task appears once, with its change request and window on the same row." -f $ip2.Count, $blocked, $overdue, $nx2.Count, $ap2.Count, $chOpen.Count, ($closed.Count + $chDone.Count)) -Before 200 -After 120
    $closedW = @($closed | ForEach-Object { & $wOf $_.'Task Name' } | Where-Object { $_ })
    $chDone2 = @($chDone | Where-Object { -not ($_.W -and $_.W -in $closedW) })
    $doneRows = @($closed | ForEach-Object { [pscustomobject]@{ Item = $_.'Task Name'; Who = (& $ppl $_); Closed = (& $nice $_.'Completed Date') } }) +
                @($chDone2 | ForEach-Object { [pscustomobject]@{ Item = @{ link = $_.Link; text = "$($_.Change) $($_.Subject)" }; Who = $_.Agent; Closed = (& $nice $_.'Closed date') } })
    $blk.DONE = if ($doneRows) { New-WTable @(@{ n = 'Item'; w = 6038 }, @{ n = 'Who'; w = 2300 }, @{ n = 'Closed'; w = 1300 }) $doneRows } else { & $none 'Nothing closed in the last 7 days.' }
    $blk.INPROGRESS = if ($ip2) { New-WTable $taskCols @($ip2 | ForEach-Object { $r = & $row $_; if (-not $r.Flag) { $r.Flag = 'In progress' }; & $enrich $_ $r }) 'Flag' } else { & $none 'Nothing in progress.' }
    $chCols = @(@{ n = 'Change'; w = 1100 }, @{ n = 'Subject'; w = 3738 }, @{ n = 'Agent'; w = 1700 }, @{ n = 'Status'; w = 1200 }, @{ n = 'Window'; w = 1900 })
    $chTab = @($ch2 | ForEach-Object { $r = & $chRow $_; [pscustomobject]@{ Change = @{ link = $r.Link; text = $r.Change }; Subject = $r.Subject; Agent = $r.Agent; Status = $r.Status; Window = $r.Window; _fill = $(if ($r.Flag) { $WX.Red }) } })
    $chElse = $chOpen.Count - $ch2.Count
    $chNote = if ($chElse) { " $chElse more $(if ($chElse -eq 1) { 'is' } else { 'are' }) shown against their tasks in items 4, 7 and 8." } else { '' }
    $blk.CHANGES = if ($ch2) { (New-WPara "Changes in the next two weeks for work not listed elsewhere on this agenda.$chNote" -After 120) + (New-WTable $chCols $chTab) + (New-WPara 'Red: the planned start has passed and the change has not started. Submit it or move the dates.' -Size 16 -Color $WX.Grey -Italic) }
                   elseif ($chOpen) { & $none "All $($chOpen.Count) open changes in the next two weeks are shown against their tasks in items 4, 7 and 8." }
                   else { & $none 'No open changes in the next two weeks.' }
    $blk.COMINGUP = if ($nx2) { New-WTable $taskCols @($nx2 | ForEach-Object { & $enrich $_ (& $row $_) }) 'Flag' } else { & $none 'Nothing new starting in the next two weeks.' }
    $apCols = @(@{ n = 'Task'; w = 4138 }, @{ n = 'Start'; w = 1000 }, @{ n = 'Due'; w = 1000 }, @{ n = 'Status'; w = 1300 }, @{ n = 'Change'; w = 2200 })
    $apTab = @($ap2 | ForEach-Object { $r = [pscustomobject]@{ Task = $_.'Task Name'; Start = (& $nice $_.'Start date'); Due = (& $nice $_.'Due date'); Status = $(if ($_.Bucket -like 'Blocked*') { 'Blocked' } else { $_.Status }) }; & $enrich $_ $r })
    $apElse = $appds.Count - $ap2.Count
    $blk.APPDS = if ($ap2) { (New-WTable $apCols $apTab) + $(if ($apElse) { New-WPara "$apElse AppDS $(if ($apElse -eq 1) { 'task is' } else { 'tasks are' }) shown above (flag AppDS)." -Size 16 -Color $WX.Grey -Italic } else { '' }) }
                 elseif ($appds) { & $none "All open AppDS tasks are shown above (flag AppDS)." } else { & $none 'No open AppDS tasks.' }
    $devCols = @(@{ n = 'Item'; w = 4638 }, @{ n = 'Type'; w = 1300 }, @{ n = 'State'; w = 1300 }, @{ n = 'Who'; w = 2400 })
    $devTab = @($dev | ForEach-Object { [pscustomobject]@{ Item = @{ link = $_.Link; text = $_.Item }; Type = $_.Type; State = $_.State; Who = $_.Who } })
    $blk.DEVBOARD = if (-not $AdoOrg) { & $none 'Azure DevOps board not connected yet; the development team gives a verbal update.' }
                    elseif ($dev) { New-WTable $devCols $devTab } else { & $none 'Nothing read from Azure DevOps.' }
    $blk.MAINTENANCE = Get-MaintenanceBlock $meet $maintKeep @($shown) $maint
    $people = @($mine | Where-Object { $_.Status -ne 'Completed' } | ForEach-Object { (& $ppl $_) -split ', ' } | Where-Object { $_ } | Sort-Object -Unique | ForEach-Object { $_ -replace '^Edward ', 'Ed ' })
    $vals = @{ MEETING_DATE = $meet.ToString('dddd d MMMM yyyy'); MEETING_TIME = $AgendaTime; LOCATION = $AgendaLocation; CHAIR = $ReportChair; MINUTES = $ReportMinutes
               ATTENDEES = ((@($people) + 'AppDS' + 'Development team') -join ', '); GENERATED = (Get-Date).ToString('d MMMM yyyy HH:mm'); NEXT_MEETING = $meet.AddDays(7).ToString('dddd d MMMM yyyy') }
    $name = "DevOps meeting agenda $($meet.ToString('yyyy-MM-dd')).docx"
    $docPath = Join-Path $OutFolder $name
    Invoke-DocxTemplate -Template $tplLocal -OutPath $docPath -Values $vals -Blocks $blk
    Write-Host ("Agenda: {0} in progress, {1} coming up, {2} other AppDS, {3} other changes, {4} done this week (each task once)." -f $ip2.Count, $nx2.Count, $ap2.Count, $ch2.Count, ($closed.Count + $chDone2.Count))
    $folderPath = "$ReportFolder/$($meet.Year)"
    if ($UseManagedIdentity -and $spDrive) {
        $enc = (($folderPath -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        if ($PSCmdlet.ShouldProcess("$folderPath/$name", 'Upload agenda')) {
            $res = Invoke-MgGraphRequest -Method PUT -Uri "v1.0/drives/$($spDrive.id)/root:/$enc/$([uri]::EscapeDataString($name)):/content" -InputFilePath $docPath -ContentType 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' -OutputType Hashtable
            Write-Host "Agenda saved: $($res.webUrl)"
        }
    } else {
        $dest = Join-Path (Split-Path $OutFolder -Parent) ($folderPath -replace '/', '\')
        if (-not (Test-Path (Join-Path $OutFolder ($ReportFolder -replace '^Team Planning/', '')))) { $dest = Join-Path $OutFolder (($folderPath -replace '^Team Planning/', '') -replace '/', '\') }
        $null = New-Item -ItemType Directory -Force -Path $dest -WhatIf:$false
        Copy-Item $docPath (Join-Path $dest $name) -Force -WhatIf:$false
        Write-Host "Agenda saved: $(Join-Path $dest $name)"
    }
    return
}

# ---------------------------------------------------------------- Report (ops meeting)
# Builds the weekly ops meeting workbook from planner-latest.csv and freshservice-changes-latest.csv:
#   Summary     per engineer: in progress, blocked, overdue, due in 14 days, closed in 7 / 30 days, open changes
#   Discuss     blocked, overdue and due-today tasks across everyone on the board
#   By person   every open item per person (overdue, blocked, in progress, due soon) and what they closed this week
#   Wider team  the same counts for everyone else assigned on the board
#   Changes     open changes whose planned start has passed or is within 14 days, by agent
# Saved as "Ops meeting agenda <meeting date>.docx" in Team Planning / Team Meetings / <year>, built from the Word template in
# Team Meetings / Templates (edit the template in Word to change the look). Run Pull first, or use -Weekly with -Modes Pull,Report.
if ($Mode -eq 'Report') {
    $pf = Join-Path $OutFolder 'planner-latest.csv'; $cf = Join-Path $OutFolder 'freshservice-changes-latest.csv'
    if (-not (Test-Path $pf)) { throw "No planner-latest.csv in ${OutFolder}: run Pull first." }
    $tasks = @(Import-Csv $pf -Encoding UTF8 | Where-Object { $_.Bucket -ne 'Documents' })
    $chg = if (Test-Path $cf) { @(Import-Csv $cf -Encoding UTF8) } else { @() }
    $today = (Get-Date).Date
    $meet = $today; while ($meet.DayOfWeek -ne $ReportMeetingDay) { $meet = $meet.AddDays(1) }
    $dt = { param($s) if ($s) { [datetime]::ParseExact($s.Substring(0, 10), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { $null } }
    $nice = { param($s) if ($s) { (& $dt $s).ToString('d MMM yyyy') } else { '' } }
    $who = { param($t) @("$($t.'Assigned To')" -split ';' | Where-Object { $_ } | ForEach-Object { if ($_ -match '^[0-9a-f]{8}-[0-9a-f]{4}-' -or $_ -match '^[A-Za-z0-9_-]{28}$') { 'Unknown account (leaver?)' } else { $_.Trim() } }) }
    foreach ($t in $tasks) {
        $t | Add-Member -NotePropertyName People -NotePropertyValue (& $who $t) -Force
        $due = & $dt $t.'Due date'; $done = $t.Status -eq 'Completed'
        $blocked = (-not $done) -and $t.Bucket -like 'Blocked*'
        $t | Add-Member -NotePropertyName Done -NotePropertyValue $done -Force
        $t | Add-Member -NotePropertyName Blocked -NotePropertyValue $blocked -Force
        $t | Add-Member -NotePropertyName InProg -NotePropertyValue ((-not $done) -and (-not $blocked) -and $t.Status -eq 'In progress') -Force
        $t | Add-Member -NotePropertyName Overdue -NotePropertyValue ((-not $done) -and (-not $blocked) -and $due -and $due -lt $today) -Force
        $t | Add-Member -NotePropertyName DueSoon -NotePropertyValue ((-not $done) -and (-not $blocked) -and $due -and $due -ge $today -and $due -le $today.AddDays(14)) -Force
        $cd = & $dt $t.'Completed Date'
        $t | Add-Member -NotePropertyName Closed7 -NotePropertyValue ($done -and $cd -and $cd -ge $today.AddDays(-7)) -Force
        $t | Add-Member -NotePropertyName Closed30 -NotePropertyValue ($done -and $cd -and $cd -ge $today.AddDays(-30)) -Force
    }
    $openCh = @($chg | Where-Object { $_.Closed -ne 'Yes' -and $_.'Planned start' -and (& $dt $_.'Planned start') -le $today.AddDays(14) -and
        ((& $dt $(if ($_.'Planned end') { $_.'Planned end' } else { $_.'Planned start' })) -ge $today.AddDays(-$StaleChangeDays)) })
    $row = {
        param($p)
        $m = @($tasks | Where-Object { $p -in $_.People })
        [pscustomobject][ordered]@{
            'Person' = $p; 'Open' = @($m | Where-Object { -not $_.Done }).Count; 'In progress' = @($m | Where-Object InProg).Count
            'Blocked' = @($m | Where-Object Blocked).Count; 'Overdue' = @($m | Where-Object Overdue).Count; 'Due in 14 days' = @($m | Where-Object DueSoon).Count
            'Closed last 7 days' = @($m | Where-Object Closed7).Count; 'Closed last 30 days' = @($m | Where-Object Closed30).Count
            'Open changes' = @($openCh | Where-Object { $_.Agent -eq $p }).Count
        }
    }
    $core = @($ReportCore)
    $summary = @($core | ForEach-Object { & $row $_ })
    $others = @($tasks | Where-Object { -not $_.Done -or $_.Closed30 } | ForEach-Object { $_.People } | Where-Object { $_ -notin $core -and $_ -ne $ReportCio } | Sort-Object -Unique)
    $wider = @($others | ForEach-Object { & $row $_ } | Where-Object { $_.Open -or $_.'Closed last 30 days' } | Sort-Object Open -Descending)
    # ---- each task once: blockers in item 4, everything else under its lead in item 5; change and window on the row
    $wOf = { param($t) if ("$t" -match '^(W\d{3,4})\b') { $Matches[1] } }
    $chByW = @{}
    foreach ($c in @($chg | Where-Object { $_.Closed -ne 'Yes' -and $_.W } | Sort-Object { & $dt $_.'Planned start' })) { if (-not $chByW.ContainsKey($c.W)) { $chByW[$c.W] = $c } }
    $maint = Get-MaintenanceItems $meet { $true }
    $mByW = @{}
    foreach ($i in @($maint.Items)) { $w = "$($i.Src.'Work plan ID')"; if ($w -and -not $mByW.ContainsKey($w)) { $mByW[$w] = $i } }
    $short = { param($d) if ($d) { $d.ToString('d MMM') } else { '' } }
    $winOf = { param($t)
        $w = & $wOf $t.'Task Name'; $c = $null; $m = $null
        if ($w) { $c = $chByW[$w]; $m = $mByW[$w] }
        $chg1 = if ($c) { @{ link = $c.Link; text = "$($c.Change) $($c.Status)" } } else { '' }
        $win = if ($c -and $c.'Planned start') { $s0 = & $dt $c.'Planned start'; $e0 = & $dt $c.'Planned end'; if ($e0 -and $e0 -ne $s0) { "$(& $short $s0) to $(& $short $e0)" } else { & $short $s0 } }
               elseif ($m) { if ($m.S -eq $m.E) { & $short $m.S } else { "$(& $short $m.S) to $(& $short $m.E)" } } else { '' }
        @($chg1, $win) }
    # the lead for each task: its owner in the work plan if they are assigned in Planner, otherwise the first board member assigned
    $ownerOf = @{}
    foreach ($r in @($rows)) { $em = @("$($r.'Assign to')" -split ';' | Where-Object { $_ })[0]; if ($r.ID -and $em) { $ownerOf["$($r.ID)"] = (($em -split '@')[0] -split '\.')[-1].ToLower() } }
    $engPeople = @($core) + @($wider | Where-Object { $_.Person -notlike 'Unknown account*' -and ($_.Open -or $_.'Closed last 7 days') } | ForEach-Object Person)
    $leadOf = { param($t)
        $on = @($engPeople | Where-Object { $_ -in $t.People })
        $w = & $wOf $t.'Task Name'
        if ($w -and $ownerOf[$w]) { $o = @($on | Where-Object { ($_ -split ' ')[-1].ToLower() -eq $ownerOf[$w] })[0]; if ($o) { return $o } }
        if ($on) { return $on[0] }
        @($t.People)[0] }
    $key = { param($t) $w = & $wOf $t.'Task Name'; if ($w) { $w } else { $t.'Task ID' } }
    $discTasks = @($tasks | Where-Object { $_.Blocked -or $_.Overdue -or ((-not $_.Done) -and $_.'Due date' -and (& $dt $_.'Due date') -eq $today) -or
                                          ((-not $_.Done) -and $_.'Due date' -and (& $dt $_.'Due date') -gt $today -and (& $dt $_.'Due date') -le $meet) })
    $shown = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($t in $discTasks) { $null = $shown.Add((& $key $t)) }
    $discuss = @($discTasks | ForEach-Object { $cw = & $winOf $_
        [pscustomobject][ordered]@{ 'Issue' = $(if ($_.Blocked) { 'Blocked' } elseif ($_.Overdue) { 'Overdue' } else { 'Due by the meeting' })
            'Task' = $_.'Task Name'; 'Who' = ($_.People -join ', '); 'Due' = (& $nice $_.'Due date'); 'Change' = $cw[0]; 'Window' = $cw[1] } } | Sort-Object Issue, Who)
    $byPerson = foreach ($t in @($tasks | Where-Object { ($_.InProg -or $_.DueSoon -or $_.Closed7) })) {
        $k = & $key $t
        if ($t.Closed7) { $cat = 'Closed this week' } elseif ($shown.Contains($k)) { continue } elseif ($t.InProg) { $cat = 'In progress' } else { $cat = 'Due in 14 days' }
        if (-not $t.Closed7) { $null = $shown.Add($k) }
        $lead = & $leadOf $t; $cw = & $winOf $t
        [pscustomobject][ordered]@{ 'Person' = $lead; 'Order' = $(switch ($cat) { 'In progress' { 1 } 'Due in 14 days' { 2 } default { 3 } }); 'Status' = $cat; 'Task' = $t.'Task Name'
            'Due' = $(if ($t.Closed7) { & $nice $t.'Completed Date' } else { & $nice $t.'Due date' }); 'Shared with' = $(@($t.People | Where-Object { $_ -ne $lead }) | ForEach-Object -Begin { $n = 0; $o = @() } -Process { $n++; if ($n -le 3) { $o += $_ } } -End { ($o -join ', ') + $(if ($n -gt 3) { " +$($n - 3) more" }) })
            'Change' = $(if ($t.Closed7) { '' } else { $cw[0] }); 'Window' = $(if ($t.Closed7) { '' } else { $cw[1] }); 'DueSort' = (& $dt $t.'Due date') }
    }
    $shownW = @($shown | Where-Object { $_ -match '^W\d{3,4}$' })
    $chOther = @($openCh | Where-Object { -not ($_.W -and $_.W -in $shownW) })
    $chRows = @($chOther | Sort-Object Agent, { & $dt $_.'Planned start' } | ForEach-Object { [pscustomobject][ordered]@{ 'Agent' = $(if ($_.Agent) { $_.Agent } else { '(no agent)' }); 'Change' = $_.Change
               'Subject' = $_.Subject; 'Status' = $_.Status; 'Planned start' = (& $nice $_.'Planned start'); 'Planned end' = (& $nice $_.'Planned end')
               'Needs' = $(if ((& $dt $_.'Planned start') -lt $today) { 'Start has passed: submit it or move the dates' } else { 'Set the real window and submit' }); 'Link' = $_.Link } })
    # ---- the Word agenda, filled into the template in Team Planning / Team Meetings / Templates
    $tplRel = "$ReportFolder/Templates/$ReportTemplate"
    $tplLocal = Join-Path $OutFolder 'ops-agenda-template.docx'
    if ($UseManagedIdentity -and $spDrive) {
        $encT = (($tplRel -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        try { Invoke-MgGraphRequest -Uri "v1.0/drives/$($spDrive.id)/root:/$($encT):/content" -OutputFilePath $tplLocal }
        catch { throw "Couldn't download the agenda template $($tplRel): $($_.Exception.Message)" }
    } else {
        # on a PC: the synced Team Meetings\Templates folder first, then the folder this script runs from (for example C:\Script\IT_OPs_Meetings)
        $tplLocal = Join-Path $OutFolder (($tplRel -replace '^Team Planning/', '') -replace '/', '\')
        if (-not (Test-Path $tplLocal) -and $PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot $ReportTemplate))) { $tplLocal = Join-Path $PSScriptRoot $ReportTemplate }
    }
    if (-not (Test-Path $tplLocal)) { throw "Agenda template not found: put '$ReportTemplate' in Team Planning\Team Meetings\Templates (or next to this script)." }
    $script:WRels = [System.Collections.Generic.List[string]]::new(); $script:WRid = 0
    $tot = { param($f) @($tasks | Where-Object $f).Count }
    $blk = @{}
    $sumCols = @(@{ n = 'Engineer'; w = 2000; bold = $true }, @{ n = 'In progress'; w = 1050 }, @{ n = 'Blocked'; w = 950 }, @{ n = 'Overdue'; w = 1050 }, @{ n = 'Due in 14 days'; w = 1100 },
                 @{ n = 'Closed last 7 days'; w = 1150 }, @{ n = 'Closed last 30 days'; w = 1200 }, @{ n = 'Open changes'; w = 1138 })
    $widCols = @(@{ n = 'Person'; w = 2638; bold = $true }, @{ n = 'Open'; w = 1000 }, @{ n = 'In progress'; w = 1200 }, @{ n = 'Blocked'; w = 1000 }, @{ n = 'Overdue'; w = 1000 },
                 @{ n = 'Due in 14 days'; w = 1300 }, @{ n = 'Closed last 30 days'; w = 1500 })
    $blk.SUMMARY = (New-WPara ("Across the board: {0} tasks in progress, {1} blocked, {2} overdue; {3} closed in the last 7 days; {4} change requests need action." -f (& $tot 'InProg'), (& $tot 'Blocked'), (& $tot 'Overdue'), (& $tot 'Closed7'), $openCh.Count) -After 120) +
        (New-WTable $sumCols @($summary | ForEach-Object { $_ | Add-Member -NotePropertyName Engineer -NotePropertyValue $_.Person -Force -PassThru })) +
        (New-WPara 'Counts include shared tasks for each person assigned. In the lists below each task appears once: blockers under item 4, everything else under its lead in item 5.' -Size 16 -Color $WX.Grey -Italic)
    $blk.DISCUSS = if ($discuss) { New-WTable @(@{ n = 'Issue'; w = 1250 }, @{ n = 'Task'; w = 3288 }, @{ n = 'Who'; w = 1550 }, @{ n = 'Due'; w = 1150 }, @{ n = 'Change'; w = 1300 }, @{ n = 'Window'; w = 1100 }) $discuss 'Issue' } else { New-WPara 'Nothing blocked, overdue or due before the meeting.' -Color $WX.Grey }
    $eng = foreach ($p in $engPeople) {
        if ($p -eq @($engPeople | Where-Object { $_ -notin $core })[0]) { New-WPara 'Wider team' -Bold -Size 24 -Color $WX.Teal -Before 280 -After 40 -KeepNext }
        $s1 = @($summary + $wider) | Where-Object Person -eq $p | Select-Object -First 1
        $items = @($byPerson | Where-Object Person -eq $p | Sort-Object Order, DueSort)
        $inFour = @($discTasks | Where-Object { $p -in $_.People }).Count
        $alsoOn = @($byPerson | Where-Object { $_.Person -ne $p -and $_.Status -ne 'Closed this week' -and ("$($_.'Shared with')" -split ', ') -contains $p } | ForEach-Object { "$(& $wOf $_.Task) ($($_.Person -replace ' .*$', ''))" } | Where-Object { $_ -notmatch '^ ' })
        (New-WPara $p -Bold -Size 22 -Color $WX.Navy -Before 200 -After 40 -KeepNext) +
        (New-WPara ("{0} in progress · {1} blocked · {2} overdue · {3} due in 14 days · {4} closed this week" -f $s1.'In progress', $s1.Blocked, $s1.Overdue, $s1.'Due in 14 days', $s1.'Closed last 7 days') -Size 18 -Color $WX.Grey -After 80 -KeepNext) +
        $(if ($items) { New-WTable @(@{ n = 'Status'; w = 1250 }, @{ n = 'Task'; w = 3338 }, @{ n = 'Due'; w = 1100 }, @{ n = 'Shared with'; w = 1350 }, @{ n = 'Change'; w = 1400 }, @{ n = 'Window'; w = 1200 }) $items 'Status' }
          else { New-WPara 'Nothing else open or closed this week.' -Color $WX.Grey }) +
        $(if ($inFour -or $alsoOn) { New-WPara ("$(if ($inFour) { "$inFour blocked, overdue or due item$(if ($inFour -ne 1) { 's' }) under item 4. " })$(if ($alsoOn) { 'Also helping on: ' + (@($alsoOn | Select-Object -First 12) -join ', ') + $(if ($alsoOn.Count -gt 12) { " and $($alsoOn.Count - 12) more" }) + '.' })") -Size 16 -Color $WX.Grey -Italic -Before 40 } else { '' })
    }
    $blk.ENGINEERS = $eng -join ''
    $blk.WIDER = if ($wider) {
        (New-WPara 'Wider team on the board' -Bold -Size 20 -Color $WX.Navy -Before 200 -After 60 -KeepNext) +
        (New-WTable $widCols $wider) +
        (New-WPara 'Everyone above also goes round the table under item 5.' -Size 16 -Color $WX.Grey -Italic)
    } else { New-WPara 'No other work on the board.' -Color $WX.Grey }
    $chCols = @(@{ n = 'Change'; w = 1000 }, @{ n = 'Subject'; w = 3638 }, @{ n = 'Agent'; w = 1500 }, @{ n = 'Status'; w = 1300 }, @{ n = 'Start'; w = 1200 }, @{ n = 'Link'; w = 1000 })
    $chTab = @($chRows | ForEach-Object { [pscustomobject]@{ Change = $_.Change; Subject = $_.Subject; Agent = $_.Agent; Status = $_.Status; Start = $_.'Planned start'
                                         Link = @{ link = $_.Link; text = 'Open' }; _fill = $(if ($_.Needs -like 'Start has passed*') { $WX.Red } else { $null }) } })
    $chElse = $openCh.Count - $chOther.Count
    $chNote = if ($chElse) { " $chElse more $(if ($chElse -eq 1) { 'is' } else { 'are' }) shown against their tasks in items 4 and 5." } else { '' }
    $blk.CHANGES = if ($chRows) {
        (New-WPara "Open changes in the next two weeks for work not listed elsewhere on this agenda.$chNote" -After 120) +
        (New-WTable $chCols $chTab) + (New-WPara 'Red: the planned start has passed and the change has not started. Submit it or move the dates.' -Size 16 -Color $WX.Grey -Italic)
    } elseif ($openCh) { New-WPara "All $($openCh.Count) open changes in the next two weeks are shown against their tasks in items 4 and 5." -Color $WX.Grey }
    else { New-WPara 'No open changes in the next two weeks.' -Color $WX.Grey }
    $vals = @{ MEETING_DATE = $meet.ToString('dddd d MMMM yyyy'); MEETING_TIME = $ReportTime; LOCATION = $ReportLocation; CHAIR = $ReportChair; MINUTES = $ReportMinutes
               ATTENDEES = ((@($engPeople | ForEach-Object { $_ -replace '^Edward ', 'Ed ' }) + "$ReportCio (CIO)") -join ', '); CIO = $ReportCio; CIO_TITLE = $ReportCioTitle; GENERATED = (Get-Date).ToString('d MMMM yyyy HH:mm'); NEXT_MEETING = $meet.AddDays(7).ToString('dddd d MMMM yyyy') }
    $blk.MAINTENANCE = Get-MaintenanceBlock $meet { $true } @($shownW) $maint
    $name = "Ops meeting agenda $($meet.ToString('yyyy-MM-dd')).docx"
    $xl = Join-Path $OutFolder $name
    Invoke-DocxTemplate -Template $tplLocal -OutPath $xl -Values $vals -Blocks $blk
    Write-Host ("Team totals: {0} in progress, {1} blocked, {2} overdue, {3} closed in the last 7 days, {4} changes needing action." -f (& $tot 'InProg'), (& $tot 'Blocked'), (& $tot 'Overdue'), (& $tot 'Closed7'), $openCh.Count)
    $folderPath = "$ReportFolder/$($meet.Year)"
    if ($UseManagedIdentity -and $spDrive) {
        $enc = (($folderPath -split '/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
        if ($PSCmdlet.ShouldProcess("$folderPath/$name", 'Upload report')) {
            $res = Invoke-MgGraphRequest -Method PUT -Uri "v1.0/drives/$($spDrive.id)/root:/$enc/$([uri]::EscapeDataString($name)):/content" -InputFilePath $xl -ContentType 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' -OutputType Hashtable
            Write-Host "Report saved: $($res.webUrl)"
            if ("$ReportMail".Trim() -match '^(\$?true|1|yes)$') {
                $to = @($ReportMailTo)
                if (-not $to) { try { $to = @((Get-AutomationVariable -Name 'AgendaMailTo') -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } catch { } }
                if (-not $to) { $to = $TeamEmails }
                $esc = { param($x) [Net.WebUtility]::HtmlEncode("$x") }
                $dItems = @($discuss | Select-Object -First 8 | ForEach-Object { "<li>$(& $esc $_.Issue): $(& $esc $_.Task) ($(& $esc $_.Who))</li>" })
                $html = "<div style='font-family:Arial,sans-serif;font-size:10.5pt;color:#13232E'>" +
                        "<p>Hi all,</p><p>The agenda for <b>$($meet.ToString('dddd d MMMM'))</b>'s IT Operations meeting ($(& $esc $ReportTime), $(& $esc $ReportLocation)) is ready:</p>" +
                        "<p><a href='$($res.webUrl)' style='font-size:12pt;font-weight:bold;color:#0E7C6B'>Open the agenda</a></p>" +
                        "<p>Across the board: $(& $tot 'InProg') tasks in progress, $(& $tot 'Blocked') blocked, $(& $tot 'Overdue') overdue, and $($openCh.Count) change requests needing action.</p>" +
                        $(if ($dItems) { "<p>To discuss first:</p><ul>$($dItems -join '')</ul>$(if ($discuss.Count -gt 8) { "<p>…and $($discuss.Count - 8) more in the agenda.</p>" })" } else { '' }) +
                        "<p>Please bring your Planner tasks up to date before the meeting: status, dates, and Blocked / waiting with a note if you're stuck. The agenda shows Planner as it stood when it was prepared.</p>" +
                        "<p>Thanks,<br>$(& $esc $ReportChair)</p></div>"
                $mail = @{ message = @{ subject = "Agenda: IT Operations meeting, $($meet.ToString('dddd d MMMM yyyy'))"; importance = 'normal'
                                       body = @{ contentType = 'HTML'; content = $html }
                                       toRecipients = @($to | ForEach-Object { @{ emailAddress = @{ address = $_ } } }) }; saveToSentItems = $true }
                if ($PSCmdlet.ShouldProcess(($to -join ', '), 'Email the agenda link')) {
                    try { $null = Invoke-Graph -Method POST -Uri "v1.0/users/$ReportMailFrom/sendMail" -Body $mail; Write-Host "Agenda emailed to $($to.Count) people from $ReportMailFrom." }
                    catch { Write-Warning "Couldn't email the agenda (check Mail.Send and the mailbox access policy): $($_.Exception.Message)" }
                }
            }
        }
    } else {
        $dest = Join-Path (Split-Path $OutFolder -Parent) ($folderPath -replace '/', '\')
        if (-not (Test-Path (Join-Path $OutFolder ($ReportFolder -replace '^Team Planning/', '')))) { $dest = Join-Path $OutFolder (($folderPath -replace '^Team Planning/', '') -replace '/', '\') }
        $null = New-Item -ItemType Directory -Force -Path $dest -WhatIf:$false
        Copy-Item $xl (Join-Path $dest $name) -Force -WhatIf:$false
        Write-Host "Report saved: $(Join-Path $dest $name)"
    }
    return
}

# ---------------------------------------------------------------- Setup (one-off)
# Renames the buckets to time horizons and the labels to the work plan's workstreams, and frees the
# retired label slots (spare, 2026 objective, the % labels) for the new labels. Use -WhatIf first.
if ($Mode -eq 'Setup') {
    $bucketMap = [ordered]@{ 'Up Next' = $B_Now; 'In Progress' = $B_Next; 'Backlog' = $B_Later; 'Blocked' = $B_Blocked; 'Complete' = $B_Done }
    foreach ($b in (Get-AllPages "v1.0/planner/plans/$PlanId/buckets")) {
        if ($bucketMap.Contains($b.name) -and $PSCmdlet.ShouldProcess("bucket '$($b.name)'", "Rename to '$($bucketMap[$b.name])'")) {
            $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/buckets/$($b.id)" -Body @{ name = $bucketMap[$b.name] } -ETag $b.'@odata.etag'
            Write-Host "Bucket: $($b.name) -> $($bucketMap[$b.name])"
        }
    }
    $rename = [ordered]@{ 'devops' = 'Platforms & DevOps'; 'systems task' = 'Systems & Infrastructure'; 'security task' = 'Security';
                          'procurement task' = 'Contracts & Governance'; 'cyber security action plan' = 'Cyber Action Plan';
                          'appds' = 'AppDS'; 'repeating task' = 'Recurring' }
    $retire = @('spare', '2026 objective', '10%', '25%', '50%', '75%', '95%')
    $newNames = @('Resilience & DR', 'Lifecycle & Refresh', 'People & Skills', 'Renewal', 'Hard deadline', 'Automation', 'Change request')
    $d = Invoke-Graph -Uri "v1.0/planner/plans/$PlanId/details"
    $slotOf = @{}; foreach ($k in $d.categoryDescriptions.Keys) { $v = $d.categoryDescriptions[$k]; if ($v) { $slotOf[$v.Trim().ToLower()] = $k } }
    $free = @(1..25 | ForEach-Object { "category$_" } | Where-Object { -not $d.categoryDescriptions[$_] })
    $free += @($retire | Where-Object { $slotOf.ContainsKey($_) } | ForEach-Object { $slotOf[$_] })
    $already = @($newNames | Where-Object { $slotOf.ContainsKey($_.ToLower()) })
    $toAdd = @($newNames | Where-Object { $_ -notin $already })
    if ($toAdd.Count -gt $free.Count) { throw "Need $($toAdd.Count) free label slots but only $($free.Count) are free." }
    # take retired labels off every task before their slots are reused
    $retSlots = @($retire | Where-Object { $slotOf.ContainsKey($_) } | ForEach-Object { $slotOf[$_] })
    if ($retSlots) {
        foreach ($t in (Get-AllPages "v1.0/planner/plans/$PlanId/tasks")) {
            $off = @{}; foreach ($k in $retSlots) { if ($t.appliedCategories -and $t.appliedCategories[$k]) { $off[$k] = $false } }
            if ($off.Count -and $PSCmdlet.ShouldProcess($t.title, "Remove retired labels")) {
                try { $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)" -Body @{ appliedCategories = $off } -ETag $t.'@odata.etag' }
                catch { Write-Warning "Could not clear labels on '$($t.title)': $($_.Exception.Message)" }
            }
        }
    }
    $cd = @{}
    foreach ($old in $rename.Keys) { if ($slotOf.ContainsKey($old)) { $cd[$slotOf[$old]] = $rename[$old] } }
    foreach ($k in $retSlots) { $cd[$k] = '' }
    for ($i = 0; $i -lt $toAdd.Count; $i++) { $cd[$free[$i]] = $toAdd[$i] }
    foreach ($k in $cd.Keys) { Write-Host ("Label slot {0}: '{1}' -> '{2}'" -f $k, $d.categoryDescriptions[$k], $cd[$k]) }
    if ($PSCmdlet.ShouldProcess('plan labels', "Update $($cd.Count) label name(s)")) {
        $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/plans/$PlanId/details" -Body @{ categoryDescriptions = $cd } -ETag $d.'@odata.etag'
        Write-Host 'Labels updated.'
    }
    Write-Host 'Next: drag the Later bucket to sit after Next 3 months, then run -Mode Buckets.'
    return
}

# ---------------------------------------------------------------- Labels
# Sets only the labels on every plan task from the workbook's Labels column: the workstream and flag labels
# switch on or off to match; retired priority labels come off team tasks; every other label is left alone.
if ($Mode -eq 'Labels') {
    $byId = @{}; foreach ($t in (Get-AllPages "v1.0/planner/plans/$PlanId/tasks")) { $byId[$t.id] = $t }
    $n = 0
    foreach ($r in $rows) {
        $id = "$($r.PlannerTaskId)".Trim()
        if (-not $id -or -not $byId.ContainsKey($id)) { continue }
        $t = $byId[$id]; $want = Get-Categories "$($r.Labels)"
        $change = @{}
        foreach ($k in $want.Keys) { $now = [bool]($t.appliedCategories -and $t.appliedCategories[$k]); if ($now -ne $want[$k]) { $change[$k] = $want[$k] } }
        if (-not $change.Count) { continue }
        if ($PSCmdlet.ShouldProcess("$($r.ID) $($t.title)", "Set labels: $($r.Labels)")) {
            try { $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$id" -Body @{ appliedCategories = $change } -ETag $t.'@odata.etag'; $n++ }
            catch { Write-Warning "Could not label $($r.ID): $($_.Exception.Message)" }
        }
    }
    Write-Host "Done. Updated labels on $n task(s)."
    return
}

# ---------------------------------------------------------------- Check
if ($Mode -eq 'Check') {
    $tasks = Get-AllPages "v1.0/planner/plans/$PlanId/tasks"
    Write-Host "Tasks in the plan: $($tasks.Count)"
    Write-Host "Buckets: $($buckets.Keys -join ', ')"
    Write-Host "Labels:  $(($LabelMap.Keys | Sort-Object) -join ', ')"
    $missingB = $rows.Bucket | Where-Object { $_ -and -not $buckets.ContainsKey($_) } | Select-Object -Unique
    $missingL = $rows.Labels | ForEach-Object { $_ -split ';' } | Where-Object { $_ -and -not $LabelMap.ContainsKey($_.Trim().ToLower()) } | Select-Object -Unique
    if ($missingB) { Write-Warning "Buckets in the workbook but not the plan: $($missingB -join ', ')" }
    if ($missingL) { Write-Warning "Labels in the workbook but not the plan (they'll be skipped): $($missingL -join ', ')" }
    $ids = @($tasks.id)
    $gone = $rows | Where-Object { $_.PlannerTaskId -and $_.PlannerTaskId -notin $ids }
    if ($gone) { Write-Warning "PlannerTaskIds not found in the plan: $(($gone.ID) -join ', ')" }
    Write-Host 'Check finished. Nothing was changed.'
    return
}

# ---------------------------------------------------------------- Push / Load
$created = 0; $updated = 0; $out = @(); $failed = @()
foreach ($r in $rows) {
    $taskId = "$($r.PlannerTaskId)".Trim()

    if ($Mode -eq 'Push' -and $taskId -and "$($r.Push)".Trim() -eq 'Yes') {
        $cur = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId"
        $body = @{
            title = $r.Title
            startDateTime = (ConvertTo-PlannerDate $r.Start); dueDateTime = (ConvertTo-PlannerDate $r.Due)
            priority = [int]$r.Priority
        }
        # A blank Labels cell means "leave this task's labels as they are".
        if ("$($r.Labels)".Trim()) { $body.appliedCategories = (Get-Categories $r.Labels) }
        $asg = Get-Assignments $r.'Assign to' $cur.assignments
        if ($asg.Count) { $body.assignments = $asg }
        if ($IncludeProgress) {
            $body.percentComplete = [int]$r.Progress
            if ($buckets.ContainsKey($r.Bucket)) { $body.bucketId = $buckets[$r.Bucket] }
        }
        if ($PSCmdlet.ShouldProcess("$($r.ID) $($r.Title)", 'Update Planner task')) {
            try {
                try {
                    Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$taskId" -ETag $cur.'@odata.etag' -Body $body | Out-Null
                } catch {
                    if ("$_" -notmatch 'FinishDateTime|StartDateTime|DueDateTime') { throw }
                    # Planner refused the new dates against the task's old ones. Send everything but the
                    # start date first (moving the due date), then the start date on its own.
                    $start = $body.startDateTime; $body.Remove('startDateTime')
                    $cur = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId"
                    Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$taskId" -ETag $cur.'@odata.etag' -Body $body | Out-Null
                    $cur = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId"
                    Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$taskId" -ETag $cur.'@odata.etag' -Body @{ startDateTime = $start } | Out-Null
                }
                Set-TaskDescription $taskId $r.Description -KeepExisting
                $updated++
                Write-Host "Updated $($r.ID): $($r.Title)"
            } catch {
                $failed += "$($r.ID) $($r.Title)"
                Write-Warning "Could not update $($r.ID): $(("$_" -split "`n" | Select-String 'message' | Select-Object -First 1))"
            }
            Start-Sleep -Milliseconds 300
        }
    }
    elseif ($Mode -eq 'Load' -and -not $taskId -and $r.Progress -ne '100') {
        $bucket = if ($buckets.ContainsKey($r.Bucket)) { $buckets[$r.Bucket] } else { $buckets[$B_Later] }
        $body = @{
            planId = $PlanId; bucketId = $bucket; title = $r.Title
            assignments = (Get-Assignments $r.'Assign to' $null)
            startDateTime = (ConvertTo-PlannerDate $r.Start); dueDateTime = (ConvertTo-PlannerDate $r.Due)
            priority = [int]$r.Priority; percentComplete = [int]$r.Progress
        }
        if ("$($r.Labels)".Trim()) { $body.appliedCategories = (Get-Categories $r.Labels) }
        if ($PSCmdlet.ShouldProcess("$($r.ID) $($r.Title)", 'Create Planner task')) {
            try {
                $t = Invoke-Graph -Method POST -Uri 'v1.0/planner/tasks' -Body $body
            } catch {
                $failed += "$($r.ID) $($r.Title)"
                Write-Warning "Could not create $($r.ID): $_"
                $out += [pscustomobject]@{ ID = $r.ID; PlannerTaskId = '' }
                continue
            }
            $taskId = $t.id
            Set-TaskDescription $taskId $r.Description
            $created++
            Write-Host "Created $($r.ID): $($r.Title)"
            Start-Sleep -Milliseconds 300
        }
    }
    $out += [pscustomobject]@{ ID = $r.ID; PlannerTaskId = $taskId }
}

$file = Join-Path $OutFolder 'planner-ids.csv'
if ($Mode -eq 'Load') {
    # Write each ID as ="..." so Excel opens it as text: IDs that start with - would otherwise become #NAME?.
    # Push no longer writes this file, so it can't overwrite the IDs from a Load.
    $out | ForEach-Object { [pscustomobject]@{ ID = $_.ID; PlannerTaskId = $(if ($_.PlannerTaskId) { '="' + $_.PlannerTaskId + '"' } else { '' }) } } |
        Export-Csv $file -NoTypeInformation -Encoding UTF8
}
Write-Host "Done. Created $created, updated $updated."
if ($failed.Count) {
    Write-Warning "$($failed.Count) task(s) not updated. In Planner, clear the Finish date on each, then run Push again:"
    $failed | ForEach-Object { Write-Host "  $_" }
}
if ($Mode -eq 'Load') { Write-Host "Paste the PlannerTaskId column from ${file} into the workbook (same row order), then link each new task to its goal in Planner." }
if ($Mode -eq 'Push') { Write-Host 'Clear the Push column in the workbook for the rows that were updated.' }
} finally {
    # Unattended: put the files this run wrote back in the Team Planning folder
    if ($UseManagedIdentity -and $spDrive -and $OutFolder -and (Test-Path $OutFolder)) {
        foreach ($f in (Get-ChildItem $OutFolder -File | Where-Object { $_.Extension -eq '.csv' -and $_.LastWriteTime -ge $runStart })) {
            try {
                $null = Invoke-MgGraphRequest -Method PUT -Uri "v1.0/drives/$($spDrive.id)/root:/$spFolder/$([uri]::EscapeDataString($f.Name)):/content" -InputFilePath $f.FullName -ContentType 'text/csv'
                Write-Host "Uploaded $($f.Name) to $LibraryFolder"
            } catch { Write-Warning "Couldn't upload $($f.Name): $($_.Exception.Message)" }
        }
    }
}
