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
    [Parameter(Mandatory)] [string] $Path,
    [string] $PlanId = 'f2xOoLgQ2Ue1DqUju-JPrJcAH9O6',
    [ValidateSet('Check', 'Push', 'Load', 'Pull', 'Number', 'Dates', 'Buckets', 'Setup', 'Labels')] [string] $Mode = 'Check',
    [int] $UpNextDays = 30,
    [string[]] $Only,
    [string[]] $Exclude = @('Renewing the Azure SAML Certificate*'),
    [string[]] $TeamEmails = @('s.evans@cabi.org', 'J.Brown@cabi.org', 'K.Duffy@cabi.org', 'S.Steele@cabi.org', 'M.Sharma@cabi.org', 'E.Robinson@cabi.org'),
    [string] $PullFile,
    [string] $WorksheetName = 'Planner sync',
    [switch] $IncludeProgress,
    [switch] $ReplaceAssignees,
    [string] $OutFolder = (Split-Path -Parent (Resolve-Path $Path))
)

$ErrorActionPreference = 'Stop'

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

Connect-MgGraph -Scopes 'Tasks.ReadWrite', 'Group.Read.All', 'User.ReadBasic.All' -NoWelcome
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
    $newNames = @('Resilience & DR', 'Lifecycle & Refresh', 'People & Skills', 'Renewal', 'Hard deadline', 'Automation')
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