<#
.SYNOPSIS
  Adds rows to the 'Work plan' tab of the IT Operations work plan for Planner tasks that are not in it yet
  (this run: W398 to W400). Workbook only: nothing is changed in Planner.

.DESCRIPTION
  For each task it inserts a whole row at the end of its workstream's section of the Work plan table, copies the
  row above (formulas, formats, month bars), then fills in the typed columns. The matching Planner sync row is
  added the same way; its PlannerTaskId column is a lookup formula, so it finds the task by W number.
  Safe to run again: IDs already on the Work plan are skipped. Before saving it checks that no ID appears twice;
  if one does, it closes without saving.

.EXAMPLE
  .\Add-WorkPlanRows.ps1 -WhatIf     # lists what it would add, opens nothing
  .\Add-WorkPlanRows.ps1
.NOTES
  Needs Excel on this PC. Close the workbook first (here and on other PCs).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Path = "$env:USERPROFILE\OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx"
)
$ErrorActionPreference = 'Stop'

$G1 = 'Goal 1: Improve Infrastructure Availability and Resilience'; $G2 = 'Goal 2: Strengthen Cyber Security and Compliance'
$SYS = 'Systems and infrastructure'; $SEC = 'Security'
$rows = @(
    [ordered]@{ ID = 'W398'; Workstream = $SYS; Task = 'Create Grafana monitoring dashboards for Active Directory and Exchange Server health'; Owner = 'Shawn Steele'; Support = ''; Effort = 3; Priority = 'Medium'; Status = 'Not started'; Goal = $G1
                Start = '2026-11-16'; Due = '2026-12-04'; Notes = 'Added in Planner (W398)' }
    [ordered]@{ ID = 'W399'; Workstream = $SEC; Task = 'Contractors dashboard'; Owner = 'Kieran Duffy'; Support = ''; Effort = 2; Priority = 'Medium'; Status = 'In progress'; Goal = $G2
                Start = '2026-11-17'; Due = '2026-12-11'; Notes = 'Added in Planner (W399). No dates in Planner; planned dates are placeholders, set the real ones in Planner' }
    [ordered]@{ ID = 'W400'; Workstream = $SEC; Task = 'Update information security policies'; Owner = 'Jamie Brown'; Support = ''; Effort = 3; Priority = 'High'; Status = 'Not started'; Goal = $G2
                Start = '2026-11-23'; Due = '2026-12-11'; Notes = 'Added in Planner (W400)' }
)

if ($WhatIfPreference) {
    $rows | ForEach-Object { Write-Host "What if: add $($_.ID) $($_.Task) ($($_.Workstream), $($_.Owner), $($_.Start) to $($_.Due), $($_.Status))" }
    return
}
if (-not (Test-Path -LiteralPath $Path)) { throw "Workbook not found: $Path" }

$xl = New-Object -ComObject Excel.Application
$xl.Visible = $false; $xl.DisplayAlerts = $false
$wb = $null; $saved = $false
try {
    $wb = $xl.Workbooks.Open($Path)
    if ($wb.ReadOnly) { throw 'The workbook opened read-only: close it in Excel (here and on other PCs) and run again.' }

    # Excel can answer "busy" while it works; wait and retry. Used only for calls that are safe to repeat.
    function Invoke-Xl([scriptblock] $Block) {
        for ($i = 1; $i -le 20; $i++) {
            try { return (& $Block) }
            catch { if ("$_" -match '0x80010001|0x8001010A|RPC_E_CALL_REJECTED|RPC_E_SERVERCALL_RETRYLATER' -and $i -lt 20) { Start-Sleep -Milliseconds (300 * $i) } else { throw } }
        }
    }
    $xl.ScreenUpdating = $false; $xl.EnableEvents = $false
    $xl.Calculation = -4135   # manual while rows go in; recalculated once before saving

    $ws = $wb.Worksheets.Item('Work plan'); $ps = $wb.Worksheets.Item('Planner sync')
    $wp = $ws.ListObjects.Item('WorkPlan'); $pst = $ps.ListObjects.Item('PlannerSync')
    $col = @{}; for ($c = 1; $c -le 60; $c++) { $h = "$($ws.Cells.Item(4, $c).Value2)"; if ($h -and -not $col.ContainsKey($h)) { $col[$h] = $c } }
    foreach ($h in 'ID', 'Workstream', 'Task', 'Source', 'Owner', 'Support', 'Effort (days)', 'Priority', 'Planner due', 'Depends on', 'Notes', 'Team goal',
                   'Status (manual)', 'Planned start', 'Planned due', 'Planner row', 'Tooling cost', 'Cost detail') {
        if (-not $col.ContainsKey($h)) { throw "Column '$h' not found on row 4 of 'Work plan'." }
    }
    $wpOffset = 3   # 'Planner sync' row n holds 'Work plan' row n+3
    if ("$($ps.Cells.Item(2, 1).Formula)" -notmatch "'Work plan'!A5$") { throw "'Planner sync'!A2 isn't ='Work plan'!A5; the layout has changed, so the workbook wasn't touched." }

    function Get-Ids { $v = $ws.Range('A5:A2000').Value2; $l = @(); for ($i = 1; $i -le 1996; $i++) { $l += "$($v[$i, 1])".Trim() }; $l }
    function Add-SheetRow($sheet, $table, [int] $row) {
        if ($table.ShowAutoFilter -and $table.AutoFilter.FilterMode) { $table.AutoFilter.ShowAllData() }
        if ($sheet.FilterMode) { $sheet.ShowAllData() }
        $xl.CutCopyMode = 0
        # Insert exactly once: if Excel says "busy", check whether the row went in before trying again.
        $before = $table.ListRows.Count
        for ($i = 1; $i -le 20; $i++) {
            try { $null = $sheet.Rows.Item($row).EntireRow.Insert(-4121); break }
            catch {
                if ("$_" -notmatch '0x80010001|0x8001010A|RPC_E_CALL_REJECTED|RPC_E_SERVERCALL_RETRYLATER') { throw "Couldn't add row $row on '$($sheet.Name)': $($_.Exception.Message)" }
                Start-Sleep -Milliseconds (300 * $i)
                $now = Invoke-Xl { $table.ListRows.Count }
                if ($now -gt $before) { break }   # it did go in
            }
        }
        if ((Invoke-Xl { $table.ListRows.Count }) -ne $before + 1) { throw "Row count on '$($sheet.Name)' changed by more than one; stopping without saving." }
        # copy the row that was pushed down (formulas, formats, month bars) into the new row
        $null = Invoke-Xl { $sheet.Rows.Item($row + 1).Copy($sheet.Rows.Item($row)) }
    }

    $added = 0
    foreach ($t in $rows) {
        $ids = Get-Ids
        if ($t.ID -in $ids) { Write-Host "  Already in the work plan: $($t.ID)"; continue }
        $last = 0
        for ($i = 0; $i -lt $ids.Count; $i++) { if ($ids[$i] -and "$($ws.Cells.Item($i + 5, $col.Workstream).Value2)" -eq $t.Workstream) { $last = $i + 5 } }
        if (-not $last) { throw "No '$($t.Workstream)' rows found." }
        # insert just above the section's last row: always inside the table, even when that row is the table's last
        $new = $last; $psr = $new - $wpOffset
        Add-SheetRow $ws $wp $new
        Add-SheetRow $ps $pst $psr
        $vals = @{ 'ID' = $t.ID; 'Workstream' = $t.Workstream; 'Task' = $t.Task; 'Source' = 'Planner'; 'Owner' = $t.Owner; 'Support' = $t.Support
                   'Effort (days)' = [double]$t.Effort; 'Priority' = $t.Priority; 'Planner due' = $null; 'Depends on' = $null; 'Notes' = $t.Notes
                   'Team goal' = $t.Goal; 'Status (manual)' = $t.Status; 'Tooling cost' = 'None'; 'Cost detail' = $null }
        Invoke-Xl {
            foreach ($k in $vals.Keys) {
                $cell = $ws.Cells.Item($new, [int]$col[$k]); $v = $vals[$k]
                if ($null -eq $v -or "$v" -eq '') { $null = $cell.ClearContents() } elseif ($v -is [double]) { $cell.Value2 = [double]$v } else { $cell.Value2 = [string]$v }
            }
            foreach ($k in 'Planned start', 'Planned due') {
                $d = [datetime]::ParseExact($(if ($k -eq 'Planned start') { $t.Start } else { $t.Due }), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                $cell = $ws.Cells.Item($new, [int]$col[$k])
                try { $cell.Value2 = [double]$d.ToOADate() } catch { $cell.Formula = "=DATE($($d.Year),$($d.Month),$($d.Day))" }
            }
            # link to Planner by W number (sort-proof; same formula as the rest of the Planner row column)
            $ws.Cells.Item($new, [int]$col['Planner row']).Formula = "=IF(COUNTIF('Import calc'!`$A`$2:`$A`$1000,""?*"")=0,"""",IFERROR(MATCH(`$A$new&"" *"",'Import calc'!`$A`$2:`$A`$1000,0),""""))"
            $null = $ps.Cells.Item($psr, 13).ClearContents()   # Push column
        }
        $added++
        Write-Host "  Added row $new`: $($t.ID) $($t.Task)"
    }

    # Safety check before saving: every ID once, and Planner sync still lined up with the Work plan.
    $ids = @(Get-Ids | Where-Object { $_ })
    $dupes = @($ids | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($dupes) { throw "These IDs now appear more than once: $($dupes -join ', '). Nothing was saved." }
    $n = $wp.ListRows.Count
    if ("$($ps.Cells.Item($n + 1, 1).Formula)" -notmatch "'Work plan'!A$($n + 4)$") { throw "Planner sync is no longer lined up with the Work plan. Nothing was saved." }

    $xl.Calculation = -4105
    $xl.CalculateFull()
    $wb.Save(); $saved = $true
    Write-Host "`nWorkbook saved: $added row(s) added. Do a Refresh All when you next open it." -ForegroundColor Green
} catch {
    Write-Host "Stopped at line $($_.InvocationInfo.ScriptLineNumber): $("$($_.InvocationInfo.Line)".Trim())" -ForegroundColor Red
    Write-Host 'The workbook was NOT saved, so nothing in it has changed.' -ForegroundColor Yellow
    throw
} finally {
    if ($wb) { $wb.Close($false) }
    $xl.Quit()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($xl)
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
}
