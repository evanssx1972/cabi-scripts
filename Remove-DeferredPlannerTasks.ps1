<#
.SYNOPSIS
  Tidies the IT Infrastructure Teams Group plan in Planner: deletes the tasks the work plan replaced or merged
  (group 1, deferred in the workload review of 26 Oct 2026) and moves the "Could Have" tasks deferred at the
  first import (group 2) into a "Deferred" bucket. The work plan workbook is not changed.

.DESCRIPTION
  Safety:
  - -WhatIf lists everything it would do and changes nothing. Run that first.
  - Each task is checked before anything happens: it must still exist, still start with its W number, and not be
    complete. Anything that doesn't match is skipped and reported.
  - Before deleting, every task (title, dates, labels, assignees, notes, checklist) is saved to
    deleted-planner-tasks-<date>.json next to this script, because Planner has no recycle bin.
  - -Keep2028 moves the 19 "Moved to 2028" tasks to the Deferred bucket instead of deleting them.
  The nightly sync leaves the Deferred bucket alone (it only moves tasks between its own buckets).

.EXAMPLE
  .\Remove-DeferredPlannerTasks.ps1 -WhatIf
  .\Remove-DeferredPlannerTasks.ps1
  .\Remove-DeferredPlannerTasks.ps1 -Keep2028
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $PlanId = 'f2xOoLgQ2Ue1DqUju-JPrJcAH9O6',
    [string] $DeferredBucket = 'Deferred',
    [switch] $Keep2028,
    [string] $OutFolder = $PSScriptRoot
)
$ErrorActionPreference = 'Stop'

# Group 1: replaced, merged or moved to 2028 in the workload review (work plan Optimisation tab) -> delete
$deleteList = @(
    @{ W = 'W110'; Id = 'AQ7TvdYKf0y1g388XCcLT5cAO2Gk'; Title = 'Quarterly renewals review, Q4 2026'; Why = 'Combined into the quarterly operations review, Q4 2026' },
    @{ W = 'W111'; Id = 'RTev2HCBAUCQpLltG1EiLJcAJpiV'; Title = 'Roadmap review with the CIO, Q1 2027'; Why = 'Combined into the quarterly operations review, Q1 2027' },
    @{ W = 'W113'; Id = 'eBY4v6ze2E-iKYe4Y-0WAJcAMggg'; Title = 'Quarterly renewals review, Q1 2027'; Why = 'Combined into the quarterly operations review, Q1 2027' },
    @{ W = 'W114'; Id = 'xwW51rul9E-qwT11uv1nNpcAAcTC'; Title = 'Roadmap review with the CIO, Q2 2027'; Why = 'Combined into the quarterly operations review, Q2 2027' },
    @{ W = 'W117'; Id = 'WKvdTFlqh0SBBsCeyrntt5cAGobE'; Title = 'Quarterly renewals review, Q2 2027'; Why = 'Combined into the quarterly operations review, Q2 2027' },
    @{ W = 'W118'; Id = 'jgPFfrR63Eea9as3Ckol4ZcALx8e'; Title = 'Roadmap review with the CIO, Q3 2027'; Why = 'Combined into the quarterly operations review, Q3 2027' },
    @{ W = 'W119'; Id = 'BLRIZH0U7Ea5QlW0lC_I8ZcAEznX'; Title = 'Quarterly renewals review, Q3 2027'; Why = 'Combined into the quarterly operations review, Q3 2027' },
    @{ W = 'W120'; Id = 'PqSX-Dg9E0idGO_iiXwkkZcAN_eZ'; Title = 'Roadmap review with the CIO, Q4 2027'; Why = 'Combined into the quarterly operations review, Q4 2027' },
    @{ W = 'W122'; Id = 'n5tjYFEVl0a7VOhgNA4xMJcAEqNF'; Title = 'Quarterly renewals review, Q4 2027'; Why = 'Combined into the quarterly operations review, Q4 2027' },
    @{ W = 'W158'; Id = '_S8B4WywoEC4fa6T9upcf5cACC7V'; Title = 'Service catalogue review, Q4 2026'; Why = 'Combined into the quarterly operations review, Q4 2026' },
    @{ W = 'W159'; Id = 'KYjgDC4qK0eVnzjdAOMtTZcAJtSB'; Title = 'Quarterly management review, Q4 2026: budget, spend, capacity and work plan re-baseline'; Why = 'Combined into the quarterly operations review, Q4 2026' },
    @{ W = 'W162'; Id = 'pYoj5AfgrEyfB90nGq-3fJcAPatf'; Title = 'Service catalogue review, Q1 2027'; Why = 'Combined into the quarterly operations review, Q1 2027' },
    @{ W = 'W163'; Id = 'QYSxOeWT_EipSNTMLVaV4ZcAPEI9'; Title = 'Quarterly management review, Q1 2027: budget, spend, capacity and work plan re-baseline'; Why = 'Combined into the quarterly operations review, Q1 2027' },
    @{ W = 'W167'; Id = 'sNpRTOZbQUmHu17wjwz4kpcALE3i'; Title = 'Service catalogue review, Q2 2027'; Why = 'Combined into the quarterly operations review, Q2 2027' },
    @{ W = 'W168'; Id = 'KT7qDFtHUEK7QCZvMPcFPZcAOvtJ'; Title = 'Quarterly management review, Q2 2027: budget, spend, capacity and work plan re-baseline'; Why = 'Combined into the quarterly operations review, Q2 2027' },
    @{ W = 'W172'; Id = 'sujSGWOjeUCTK07L4a_f-ZcAA21p'; Title = 'Service catalogue review, Q3 2027'; Why = 'Combined into the quarterly operations review, Q3 2027' },
    @{ W = 'W173'; Id = 'CmTEHdqS00SgFtiI6dHQLZcAPc2B'; Title = 'Quarterly management review, Q3 2027: budget, spend, capacity and work plan re-baseline'; Why = 'Combined into the quarterly operations review, Q3 2027' },
    @{ W = 'W177'; Id = 'ojnEtps5VUSyazpXErD9xZcAHHEj'; Title = 'Quarterly management review, Q4 2027: budget, spend, capacity and work plan re-baseline'; Why = 'Combined into the quarterly operations review, Q4 2027' },
    @{ W = 'W256'; Id = '4mrKmLHDVEu7lUplRYKmgpcAKvey'; Title = 'Demand triage, Q1 2027: decide on new business requests'; Why = 'Combined into the quarterly operations review, Q1 2027' },
    @{ W = 'W257'; Id = 's2sYvukmwUqF7cIwxsUpgZcAMVxc'; Title = 'Demand triage, Q2 2027: decide on new business requests'; Why = 'Combined into the quarterly operations review, Q2 2027' },
    @{ W = 'W258'; Id = 'izTKxN1Dgk-rL2wWHqFQe5cAA7AB'; Title = 'Demand triage, Q3 2027: decide on new business requests'; Why = 'Combined into the quarterly operations review, Q3 2027' },
    @{ W = 'W259'; Id = '_W4XMpTxWUq_LI7yHFaQl5cAAOK6'; Title = 'Demand triage, Q4 2027: decide on new business requests'; Why = 'Combined into the quarterly operations review, Q4 2027' },
    @{ W = 'W104'; Id = 'gKj7_TDuSECyJNMx1HtaqJcAM0iQ'; Title = 'Decommission FC630 hosts and FX2 chassis; retire the SCv3020'; Why = 'Hyper-V work starts in June 2027: build in June, wave 1 Jul to Sep, wave 2 Sep to Nov, so ' },
    @{ W = 'W153'; Id = 'PWwTba-_XkKLzrG_L-2r45cAHbl8'; Title = 'Asset register reconciliation, Q2 2027 (PDQ, Xensam, lifecycle catalogue)'; Why = 'Asset register reconciliation twice a year (Q1, Q3), with Xensam and PDQ reports' },
    @{ W = 'W155'; Id = '9LWBHqAsS0SoJc2mdeyZu5cAGW9M'; Title = 'Asset register reconciliation, Q4 2027 (PDQ, Xensam, lifecycle catalogue)'; Why = 'Asset register reconciliation twice a year (Q1, Q3), with Xensam and PDQ reports' },
    @{ W = 'W251'; Id = 'tcPd19khckGiwOIa7NiGVpcAD26S'; Title = 'Create India Infrastructure Hardware Refresh Plan'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W008'; Id = 'LBUfJ4H500Co945jmv5aeZcAME9a'; Title = 'Create Backup/DR plan for AKS'; Why = 'Merged into the AppDS backup and restore build (W278), which documents the AKS backup and ' },
    @{ W = 'W009'; Id = 'ZUh8BdoarkOQFOXYulm5DZcAK-Fn'; Title = 'AKS recovery test (non-production namespace)'; Why = 'Merged into the Kubernetes DR test (W297): one rebuild and restore test' },
    @{ W = 'W011'; Id = 'xkecc2G-YUmRkKHEdC7az5cAJIYq'; Title = 'Onboard the DevOps engineer and hand over AKS'; Why = 'Post not being filled in 2027' },
    @{ W = 'W015'; Id = 'Iw_pRgKimUKhFpxEEFGtrJcAKlGW'; Title = 'Review & Simplify cabi.org Network Configuration (2026)'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W016'; Id = '3bG_YAFNvEqGEpg7b-1dC5cAH1qV'; Title = 'Automated security testing in the CI/CD pipeline'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W188'; Id = 'TSRbrWOlVkOJAYcM6eUNpJcAKNoi'; Title = 'Setup infrastructure Security Alerts for K8s Components'; Why = 'Merged into forwarding Kubernetes audit logs to the SIEM with detection rules (W315)' },
    @{ W = 'W189'; Id = 'SsaPnjVW506TFp0FawK8vZcAHios'; Title = 'Docker Hub Alternative Investigation'; Why = 'Deferred to 2028 to free capacity' },
    @{ W = 'W190'; Id = '6se4v5BcfkqMBnV3chMAB5cAF29-'; Title = 'Upgrade NGINX controller-v1.12.1 (Zero Day) Dev/Stage (https://github.com/kubernetes/ingress-nginx/releases/tag/controller-v1.12.1)'; Why = 'Dev and staging move to AKS behind the Gateway API (W003), so the dev/stage NGINX controll' },
    @{ W = 'W080'; Id = '6KJimhIDa0OZM2NeFBq9e5cAChD0'; Title = 'Conduct Controlled Internet Failover Test'; Why = 'Merged into the HQ and Silwood internet failover test in Q3 (W088): one test a year' },
    @{ W = 'W086'; Id = 'brFL0FkW4Eemnt5MX__4jpcAMptD'; Title = 'Tabletop exercise, theoretical: ransomware on a file server'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W051'; Id = 'e5qxHb9eck6_AbbJtMWcuJcAKDgu'; Title = 'Create Network Security Policy'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W058'; Id = 'QRDcXAFhiUmt7F8OI7RwkpcAJ2Vs'; Title = 'Review the infosec and AI policies'; Why = 'Merged into the annual review of all security policies (W148)' },
    @{ W = 'W060'; Id = 'sj0mZXyqWEW_l2WpRqp_6JcAInT0'; Title = 'Move the password manager pilot to production for key staff'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W061'; Id = 'YjUOdZ2jZU276kMKFzDV5ZcAIfvV'; Title = 'Single sign-on gap audit (systems not using AD or Entra ID)'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W066'; Id = 'QfMzAyCSNkWFAXAMC9ZExJcAH7Z1'; Title = 'Global asset disposal procedure'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W067'; Id = 'w8QJAEYp40uc85ZrmpiFO5cAMvYZ'; Title = 'End-of-life software register and technology sprawl policy'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W071'; Id = '14Z3nBfXSUWG79HfwLGM05cACgUK'; Title = 'POC Cisco Duo 2FA for Servers'; Why = 'Only if a gap remains after the just-in-time pilot (W217) and the privileged password deci' },
    @{ W = 'W073'; Id = 'bRBNJP44kEaJ2jYuyB5z-5cAN3dr'; Title = 'Zero-trust target state'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W074'; Id = 'wnkxDMaadkSo4DUxdWk9bpcABRDE'; Title = 'Cryptographic audit (harvest now, decrypt later)'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W182'; Id = 'sdUHVkahR0-LsexyrVgmMJcAH37G'; Title = 'Targeted security training for the technical team'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W184'; Id = 'vBqBJlneK0-KpX_IgpOejJcAD-Gt'; Title = 'Security awareness programme: informal knowledge-sharing sessions'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W185'; Id = 'mya1LmEANUiUpkYJVPXH3pcAF1SG'; Title = 'Third-party platform risk reviews with product owners'; Why = 'Merged into the third-party risk management process (W059)' },
    @{ W = 'W224'; Id = 'DPhnsEnA3ESSSR2zAzZHZ5cACgtp'; Title = 'CoPilot Security Enhancements'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W229'; Id = 'FKNKBfXC_U-Ws1OKTFw_zpcAAHYs'; Title = 'Review LAPS Setup for Laptops/Servers'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W230'; Id = 'IUyTNkWQtEqibl8g3ETx_ZcAILBu'; Title = 'Azure Enterprise Applications – Admin'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W232'; Id = '2UAqZSYnbEqs_PSJpWxbjpcACfoJ'; Title = 'Investigate Privileged Password Management Solution'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W036'; Id = 'oDLwpCfq_UmmiiCq1eYBQ5cAH2Es'; Title = 'Upgrade or retire Server 2016 servers, batch 2 (10 servers)'; Why = 'Server 2016 batch 2 is rebuilt on a current Windows Server version during Hyper-V wave 2 (' },
    @{ W = 'W038'; Id = 'VHv4KODJ1Ue1HULlb8J9epcAGQ7M'; Title = 'Create Site Security Search Code'; Why = 'Moved to 2028: not essential in 2027, and the time is needed for incidents, tickets and su' },
    @{ W = 'W201'; Id = '-9WuRiPbT0OlcfUvLY2b45cAHkOD'; Title = 'Certificate management/automation solution'; Why = 'Replaced by the certificate auto-renewal task (Automation)' },
    @{ W = 'W204'; Id = 'gKUEosAJ8U2hJQ47L6Wg25cALyWG'; Title = 'cabi.org DNS House Keeping'; Why = 'Merged into the cabi.org DNS review (W202)' },
    @{ W = 'W205'; Id = '4uJzY7nvh0aefHbQnNJAWZcAPKc1'; Title = 'Implement FortiClient 8 SSL VPN with Azure MFA and Machine Certificate Authentication'; Why = 'FortiOS 7.6 drops SSL VPN tunnel mode' }
)
# Group 2: "Could Have" tasks set to Deferred when Planner was first imported -> move to the Deferred bucket
$deferList = @(
    @{ W = 'W254'; Id = 'LImoVGiPc0e_hJ49dBuQqZcAHnkZ'; Title = 'Create System/Product Owners Manual'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W192'; Id = 'n1pGWk0hYEKnqUyrVxPxUpcAJyWh'; Title = 'Setup Dev/Staging Monitoring/Alerts'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W250'; Id = 'm5wr1GRzQ02zMiIWV-jdcZcAHeWF'; Title = 'SharePoint/Office 365 Online Disaster Recovery Options (SE/BR)'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W234'; Id = 'QNwj5IGmSkS5HYPPn24SPZcALg9f'; Title = 'Investigate Global Secure Access'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W235'; Id = 'Yjne87Dd80qr7O0KZNByiJcADafc'; Title = 'Xupervisor - Computers without Antivirus'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W236'; Id = 'aEHc8KW25ku-Hqv7SI0FPpcAFzCo'; Title = 'Xupervisor - Malware'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W237'; Id = '9E8xd-Q9NEGx-_zoYB3Z2pcAJ2oG'; Title = 'Xupervisor - Reached EOL'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W238'; Id = 'qbeP5kR6YkCrR-favs7hdpcACc6g'; Title = 'Xupervisor - GDPR Risk'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W239'; Id = 'p8OFmjDuMkC2rBJlLjxCoJcAAaXU'; Title = 'Xupervisor - Blocklisted Applications'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W240'; Id = 'oh6sakTbAEC-GJulEa9AIpcACB_M'; Title = 'Investigating NextDNS'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W241'; Id = 'VA6o2iFIKUOXbdBbzlaJApcALr7j'; Title = 'Heimdal Apps Installation'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W207'; Id = '8sNGi4odnkaCU8gBzRsIvpcAGBD5'; Title = 'Freshservice - Azure DevOps Integration'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W208'; Id = 'LzDMBIthtEmwKfdB-o5XJZcADpNO'; Title = '2026 Investigate Automated Certificate Renewals'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W209'; Id = 'Mft4Cfv3pUu3JOcuHh6OoZcAOe_A'; Title = '0 - Systems Engineering Planner Standards & Best Practices'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W210'; Id = 'CBx9skZpqkqOjdHH7a3-uJcAAjMM'; Title = 'ML Server Red Hat patch version'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W211'; Id = 'NnZ8g37MTUuliVmcldwfXpcAKFyk'; Title = 'Create Azure Application owners List'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' },
    @{ W = 'W212'; Id = 'YWAI0V-mx0y2Gy2o8quiPpcAGe-L'; Title = 'HQ-EMS001 is constantly filling the disk up'; Why = 'Added from Planner (export 24 Oct 2026): dates and effort estimated where Planner had none' }
)
if ($Keep2028) {
    $moved = @($deleteList | Where-Object { $_.Why -match '2028' })
    $deleteList = @($deleteList | Where-Object { $_.Why -notmatch '2028' })
    $deferList = @($deferList) + $moved
}

function Invoke-Graph([string] $Method = 'GET', [string] $Uri, $Body, [string] $ETag) {
    $h = @{}; if ($ETag) { $h['If-Match'] = $ETag }; if ($Method -in 'POST', 'PATCH') { $h['Prefer'] = 'return=representation' }
    for ($i = 1; $i -le 5; $i++) {
        try {
            $req = @{ Method = $Method; Uri = $Uri; Headers = $h; OutputType = 'Hashtable' }
            if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 8 -Compress); $req.ContentType = 'application/json' }
            return Invoke-MgGraphRequest @req
        } catch {
            $code = $_.Exception.Response.StatusCode.value__
            if ($code -eq 404) { return $null }
            if ($code -in 409, 412, 429, 503, 504 -and $i -lt 5) { Start-Sleep -Seconds (3 * $i); continue }
            throw
        }
    }
}

Import-Module Microsoft.Graph.Authentication
Connect-MgGraph -Scopes 'Tasks.ReadWrite', 'Group.Read.All' -NoWelcome
$plan = Invoke-Graph -Uri "v1.0/planner/plans/$PlanId"; Write-Host "Plan: $($plan.title)"

function Get-Checked($item) {
    $t = Invoke-Graph -Uri "v1.0/planner/tasks/$($item.Id)"
    if (-not $t) { Write-Warning "  $($item.W): not found in Planner (already deleted?) - skipped"; return $null }
    if ($t.title -notmatch "^$($item.W)\b") { Write-Warning "  $($item.W): task $($item.Id) is now titled '$($t.title)' - skipped"; return $null }
    if ($t.percentComplete -ge 100) { Write-Warning "  $($t.title): completed in Planner - left alone"; return $null }
    $t
}

# ---- group 2 (and -Keep2028): move to the Deferred bucket
Write-Host "`nMove to '$DeferredBucket' ($($deferList.Count))" -ForegroundColor Cyan
$bucket = @((Invoke-Graph -Uri "v1.0/planner/plans/$PlanId/buckets").value | Where-Object { $_.name -eq $DeferredBucket })[0]
if (-not $bucket -and $PSCmdlet.ShouldProcess("bucket '$DeferredBucket'", 'Create')) {
    $bucket = Invoke-Graph -Method POST -Uri 'v1.0/planner/buckets' -Body @{ name = $DeferredBucket; planId = $PlanId; orderHint = ' !' }
    Write-Host "  Created bucket '$DeferredBucket'"
}
$moved = 0; $skipped = 0
foreach ($i in $deferList) {
    $t = Get-Checked $i; if (-not $t) { $skipped++; continue }
    if ($bucket -and $t.bucketId -eq $bucket.id) { Write-Host "  Already in $DeferredBucket`: $($t.title)"; continue }
    if ($PSCmdlet.ShouldProcess($t.title, "Move to '$DeferredBucket'")) {
        $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)" -ETag $t.'@odata.etag' -Body @{ bucketId = $bucket.id }
        Write-Host "  Moved: $($t.title)"; $moved++
    }
}

# ---- group 1: back up, then delete
Write-Host "`nDelete ($($deleteList.Count))" -ForegroundColor Cyan
$backup = @(); $toDelete = @()
foreach ($i in $deleteList) {
    $t = Get-Checked $i; if (-not $t) { $skipped++; continue }
    $d = Invoke-Graph -Uri "v1.0/planner/tasks/$($t.id)/details"
    $backup += [ordered]@{ W = $i.W; why = $i.Why; task = $t; details = $d }
    $toDelete += $t
}
$deleted = 0
if ($toDelete) {
    $file = Join-Path $OutFolder ("deleted-planner-tasks-{0}.json" -f (Get-Date -Format 'yyyy-MM-dd-HHmm'))
    if ($PSCmdlet.ShouldProcess($file, "Save a backup of $($toDelete.Count) task(s)")) {
        $backup | ConvertTo-Json -Depth 10 | Set-Content -Path $file -Encoding UTF8
        Write-Host "  Backup saved: $file"
    }
    foreach ($t in $toDelete) {
        if ($PSCmdlet.ShouldProcess($t.title, 'Delete from Planner')) {
            $cur = Invoke-Graph -Uri "v1.0/planner/tasks/$($t.id)"
            if ($cur) { $null = Invoke-Graph -Method DELETE -Uri "v1.0/planner/tasks/$($t.id)" -ETag $cur.'@odata.etag'; Write-Host "  Deleted: $($t.title)"; $deleted++ }
            Start-Sleep -Milliseconds 300
        }
    }
}
Write-Host "`nDone. Moved $moved, deleted $deleted, skipped $skipped." -ForegroundColor Green
if (-not $WhatIfPreference) { Write-Host 'The work plan keeps these rows as Deferred; they drop off Planner views after the next Pull and Refresh All.' }
