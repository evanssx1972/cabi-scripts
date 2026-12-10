<#
.SYNOPSIS
    Daily Active Directory health check - colour-coded HTML email + full HTML report.

.DESCRIPTION
    Runs a set of AD health checks against every domain controller in the current domain,
    grades every result (OK / Info / Warning / Critical / Check Failed), and emails an
    Outlook-friendly HTML summary with a per-DC status matrix. The full report (including
    raw command output) is attached, and saved to disk alongside a CSV of every result.

    Checks
      Connectivity  ICMP + TCP 88/135/389/445/3268/5985 per DC
      Services      NTDS, Netlogon, KDC, DNS, DFSR, W32Time, ADWS ... per DC (via WinRM)
      Disk/Uptime   Free space per fixed disk, days since last boot
      Events        Error/Critical counts: Directory Service, DFS Replication, DNS Server, System
      Replication   repadmin /showrepl * /csv - per-link failures + last-success age, error codes decoded
      DCDiag        Per-DC dcdiag (run in parallel) with failed-test extraction
      DNS           Per-DC dcdiag /test:dns (sub-test aware), DC locator SRV check, external resolution
      Time          w32tm /monitor offsets vs PDC, time-source sanity per DC (CMOS / Hyper-V provider)
      SYSVOL        SYSVOL/NETLOGON shares, DFSR replicated-folder state, DFSR backlog to/from PDC
      FSMO          All five role holders reachable
      Backup        Last AD backup per naming context (repadmin /showbackup)
      Accounts      Inactive users, stale computers, lockouts, krbtgt password age, AD Recycle Bin
      Privileged    Membership diff of privileged groups vs stored baseline (+ change history CSV)
      Certs         Server-auth / KDC certificate expiry per DC (latest cert per purpose)
      Patching      Pending reboot + days since last successful update per DC
      Group Policy  AD/SYSVOL version mismatch, missing/orphaned SYSVOL folders, unlinked GPOs
      Security      Non-expiring privileged passwords, AS-REP roastable, Kerberoastable admins,
                    Protected Users coverage, unconstrained delegation, LAPS coverage

.EXAMPLE
    .\Daily-ADHealthCheck.ps1
.EXAMPLE
    .\Daily-ADHealthCheck.ps1 -NoEmail -Verbose          # run and save report only
.EXAMPLE
    .\Daily-ADHealthCheck.ps1 -EmailOnlyOnIssues          # stay quiet on healthy days

.NOTES
    Version : 2.1  (2026-10-15)   Systems Engineering
    Requires: Windows PowerShell 5.1+, RSAT AD DS tools (ActiveDirectory module, repadmin, dcdiag),
              WinRM (5985) to DCs for service/disk/event/SYSVOL checks.
              Optional: DnsServer module (forwarder listing), dfsrdiag.exe (RSAT-DFS-Mgmt-Con) for backlog,
              GroupPolicy module (RSAT GPMC) for GPO checks.
    Exit    : 0 healthy, 1 warnings, 2 critical or checks failed, 3 email send failed.
#>
#Requires -Version 5.1
#Requires -Modules ActiveDirectory
[CmdletBinding()]
param(
    [string]       $ReportRoot        = 'C:\Scripts\Reports',
    [string]       $SmtpServer        = 'mail.cabi.org',
    [int]          $SmtpPort          = 25,
    [string]       $MailFrom          = 'adhealth@cabi.org',
    [string[]]     $MailTo            = @('systems@cabi.org'),
    [switch]       $UseSsl,
    [pscredential] $SmtpCredential,
    [switch]       $NoEmail,
    [switch]       $EmailOnlyOnIssues,
    [switch]       $SkipDcDiag,
    [switch]       $SkipDfsrBacklog
)

#region ========================== Configuration ==========================
$ScriptVersion = '2.1'

$Thresholds = @{
    InactiveUserDays        = 90
    StaleComputerDays       = 90
    EventLookbackHours      = 24
    MaxStratum              = 6      # DCs normally sit at PDC stratum + 1
    TimeOffsetWarnSec       = 1
    TimeOffsetCritSec       = 5      # Kerberos breaks at 300s; flag well before that
    ReplLastSuccessWarnHrs  = 6      # inter-site default schedule is 3h
    ReplLastSuccessCritHrs  = 24
    DiskFreeWarnPct         = 15
    DiskFreeCritPct         = 10
    UptimeWarnDays          = 45     # likely missed patching
    BackupWarnDays          = 2
    BackupCritDays          = 7
    DfsrBacklogWarn         = 50
    DfsrBacklogCrit         = 500
    LockoutWarnCount        = 10
    KrbtgtPwdWarnDays       = 180
    CertWarnDays            = 30     # DC server-auth / KDC certificate expiry
    CertCritDays            = 7
    PatchWarnDays           = 40     # days since last successful update install
    PatchCritDays           = 75
    LapsCoverageWarnPct     = 90     # % of enabled non-DC Windows computers with a LAPS password
}

# Groups whose (recursive) user members are treated as privileged for security-posture checks
$SecurityPrivGroups = @('Domain Admins','Enterprise Admins','Schema Admins','Administrators')

# Event log -> number of Error/Critical events in the lookback window that raises a Warning
$EventLogThresholds = [ordered]@{
    'Directory Service' = 1
    'DFS Replication'   = 1
    'DNS Server'        = 5
    'System'            = 10
}

$CoreServices     = @('NTDS','Netlogon','Kdc','W32Time','DFSR','ADWS','IsmServ','SamSs','LanmanServer','LanmanWorkstation','RpcSs')
$OptionalServices = @('DNS')     # not every DC is a DNS server

$PrivGroups = @('Domain Admins','Enterprise Admins','Schema Admins','Administrators',
                'Account Operators','Backup Operators','Server Operators','Group Policy Creator Owners')
$PrivChangeStatus = 'Warning'    # set to 'Critical' if any privileged change should page someone

$ExternalTestName    = 'www.microsoft.com'
$DcDiagWarnOnlyTests = @('SystemLog','DFSREvent','KccEvent','FrsEvent')   # noisy tests -> Warning, not Critical

$Timeouts = @{ DcDiag = 300; Repadmin = 180; W32tmMonitor = 120; Dfsrdiag = 90; Remote = 180 }
$MaxParallel   = 8
$RetentionDays = 30

# Paths
$TodayTag    = Get-Date -Format 'yyyyMMdd'
$BaselineDir = Join-Path $ReportRoot 'baselines'
$LogFile     = Join-Path $ReportRoot "ADHealth_$TodayTag.log"
$HtmlFile    = Join-Path $ReportRoot "ADHealth_$TodayTag.html"
$CsvFile     = Join-Path $ReportRoot "ADHealth_$TodayTag.csv"
#endregion

#region ========================== Bootstrap ==============================
$StartTime = Get-Date
foreach ($d in $ReportRoot, $BaselineDir) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
$TranscriptOn = $false
try { Start-Transcript -Path $LogFile -Append -ErrorAction Stop | Out-Null; $TranscriptOn = $true } catch {}

# Shared state (hashtable so child scopes mutate the same object)
$Ctx = @{
    Domain    = $null
    Forest    = $null
    DCs       = @()
    PDC       = $null
    Reachable = New-Object System.Collections.Generic.List[string]
    WinRM     = New-Object System.Collections.Generic.List[string]
    Remote    = @{}
    Tools     = @{}
}
$Results     = New-Object System.Collections.Generic.List[object]
$RawSections = New-Object System.Collections.Generic.List[object]
#endregion

#region ========================== Status model ===========================
$StatusRank = @{ OK = 0; Info = 0; Warning = 1; Error = 2; Critical = 3 }
$StatusStyle = @{
    OK       = @{ Fg = '#1e6b34'; Bg = '#e3f4e8'; Solid = '#2e8b57'; Label = 'OK';           Short = 'OK'   }
    Info     = @{ Fg = '#0b4f8a'; Bg = '#e6f0fa'; Solid = '#3b7fc4'; Label = 'INFO';         Short = 'INFO' }
    Warning  = @{ Fg = '#7a5200'; Bg = '#fff3cd'; Solid = '#e0a800'; Label = 'WARNING';      Short = 'WARN' }
    Error    = @{ Fg = '#5b2c91'; Bg = '#efe6fa'; Solid = '#7b45b8'; Label = 'CHECK FAILED'; Short = 'ERR'  }
    Critical = @{ Fg = '#9b1c1c'; Bg = '#fde2e2'; Solid = '#c62828'; Label = 'CRITICAL';     Short = 'CRIT' }
    NA       = @{ Fg = '#888888'; Bg = '#f2f3f5'; Solid = '#999999'; Label = 'N/A';          Short = '&ndash;' }
}

function Add-Result {
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('OK','Info','Warning','Error','Critical')][string]$Status,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Target = 'Domain',
        [string]$Detail = ''
    )
    $Results.Add([pscustomobject]@{
        Category = $Category; Check = $Check; Target = $Target; Status = $Status
        Rank = $StatusRank[$Status]; Message = $Message; Detail = $Detail
    })
    Write-Verbose ("[{0,-8}] {1} / {2} / {3}: {4}" -f $Status, $Target, $Category, $Check, $Message)
}

function Add-Raw([string]$Title, [string]$Text) {
    $RawSections.Add([pscustomobject]@{ Title = $Title; Text = $Text })
}

function Get-WorstStatus([string[]]$Statuses) {
    $Statuses = @($Statuses | Where-Object { $_ })
    if (-not $Statuses.Count) { return 'NA' }
    $max = ($Statuses | ForEach-Object { $StatusRank[$_] } | Measure-Object -Maximum).Maximum
    if ($max -eq 0) { if ($Statuses -contains 'OK') { return 'OK' } else { return 'Info' } }
    return ($Statuses | Where-Object { $StatusRank[$_] -eq $max } | Select-Object -First 1)
}

function Get-ThresholdStatus([double]$Value, [double]$Warn, [double]$Crit, [switch]$LowerIsWorse) {
    if ($LowerIsWorse) {
        if ($Value -le $Crit) { 'Critical' } elseif ($Value -le $Warn) { 'Warning' } else { 'OK' }
    } else {
        if ($Value -ge $Crit) { 'Critical' } elseif ($Value -ge $Warn) { 'Warning' } else { 'OK' }
    }
}

function Get-ShortName([string]$Name) {
    if ($Name -eq 'Domain') { return 'Domain' }
    return ($Name -split '\.')[0].ToUpper()
}

# Wraps each check so an unexpected exception becomes a visible "Check failed" row
function Invoke-Check([string]$Name, [scriptblock]$Body) {
    Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $Name)
    try { & $Body }
    catch {
        Add-Result $Name 'Check execution' Error "Unhandled error: $($_.Exception.Message)" -Detail ($_ | Out-String)
    }
}
#endregion

#region ========================== Helpers ================================
# Run a native exe with captured output and a hard timeout (no Start-Job, no scope loss)
function Start-Native([string]$FilePath, [string]$ArgumentString) {
    $h = [pscustomobject]@{ Command = "$FilePath $ArgumentString"; Process = $null; OutTask = $null; ErrTask = $null; Started = Get-Date; StartError = $null }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $FilePath
        $psi.Arguments              = $ArgumentString
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $enc = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        $psi.StandardOutputEncoding = $enc
        $psi.StandardErrorEncoding  = $enc
        $p = [Diagnostics.Process]::Start($psi)
        $h.Process = $p
        $h.OutTask = $p.StandardOutput.ReadToEndAsync()
        $h.ErrTask = $p.StandardError.ReadToEndAsync()
    } catch { $h.StartError = $_.Exception.Message }
    $h
}

function Complete-Native($Handle, [int]$TimeoutSec) {
    if ($Handle.StartError) {
        return [pscustomobject]@{ Command = $Handle.Command; Output = ''; ExitCode = -1; Failed = $true; Error = "Could not start: $($Handle.StartError)" }
    }
    $remainingMs = [int][math]::Max(1000, ($TimeoutSec * 1000) - ((Get-Date) - $Handle.Started).TotalMilliseconds)
    $timedOut = -not $Handle.Process.WaitForExit($remainingMs)
    if ($timedOut) { try { $Handle.Process.Kill() } catch {}; $null = $Handle.Process.WaitForExit(5000) }
    else { $Handle.Process.WaitForExit() }
    $out = ''
    if ($Handle.OutTask.Wait(5000)) { $out += $Handle.OutTask.Result }
    if ($Handle.ErrTask.Wait(5000)) { $out += $Handle.ErrTask.Result }
    $code = -1; if (-not $timedOut) { try { $code = $Handle.Process.ExitCode } catch {} }
    [pscustomobject]@{
        Command  = $Handle.Command
        Output   = $out
        ExitCode = $code
        Failed   = $timedOut
        Error    = $(if ($timedOut) { "Timed out after ${TimeoutSec}s" } else { $null })
    }
}

function Invoke-Native([string]$FilePath, [string]$ArgumentString, [int]$TimeoutSec = 120) {
    Complete-Native (Start-Native $FilePath $ArgumentString) $TimeoutSec
}

# $Jobs: key -> @{ File = 'x.exe'; Args = '...' }. Runs up to $Throttle at once.
function Invoke-NativeBatch([hashtable]$Jobs, [int]$TimeoutSec, [int]$Throttle = $MaxParallel) {
    $out  = @{}
    $keys = @($Jobs.Keys)
    for ($i = 0; $i -lt $keys.Count; $i += $Throttle) {
        $batch   = $keys[$i..([math]::Min($i + $Throttle, $keys.Count) - 1)]
        $handles = @{}
        foreach ($k in $batch) { $handles[$k] = Start-Native $Jobs[$k].File $Jobs[$k].Args }
        foreach ($k in $batch) { $out[$k] = Complete-Native $handles[$k] $TimeoutSec }
    }
    $out
}

function Test-TcpPort([string]$ComputerName, [int]$Port, [int]$TimeoutMs = 2000) {
    $c = New-Object Net.Sockets.TcpClient
    try {
        $iar = $c.BeginConnect($ComputerName, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $c.EndConnect($iar); return $true }
        return $false
    } catch { return $false }
    finally { $c.Close() }
}

function ConvertTo-DateSafe([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s) -or $s.Trim() -eq '0') { return $null }
    $dt = [datetime]::MinValue
    if ([datetime]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$dt)) { return $dt }
    if ([datetime]::TryParse($s, [Globalization.CultureInfo]::CurrentCulture,   [Globalization.DateTimeStyles]::None, [ref]$dt)) { return $dt }
    return $null
}

$ReplErrorText = @{
    5             = 'Access denied'
    1256          = 'Remote system not available'
    1396          = 'Logon failure: target account name incorrect (SPN/Kerberos)'
    1722          = 'RPC server unavailable'
    1753          = 'No endpoints available from endpoint mapper'
    1818          = 'RPC call cancelled (timeout)'
    1908          = 'Could not find the domain controller'
    8453          = 'Replication access denied'
    8456          = 'Source DC is rejecting replication requests'
    8457          = 'Destination DC is rejecting replication requests'
    8524          = 'DNS lookup failure'
    8606          = 'Insufficient attributes (lingering objects)'
    8614          = 'Tombstone lifetime exceeded since last replication'
    -2146893022   = 'Target principal name is incorrect (Kerberos)'
}

$DfsrStateText = @{ 0 = 'Uninitialized'; 1 = 'Initialized'; 2 = 'Initial Sync'; 3 = 'Auto Recovery'; 4 = 'Normal'; 5 = 'In Error' }
#endregion

#region ========================== Remote collector =======================
# Runs ON each DC via WinRM. Must be self-contained.
$RemoteScript = {
    param([string[]]$Services, [int]$LookbackHours, [string[]]$Logs)
    $since = (Get-Date).AddHours(-$LookbackHours)
    $o = @{}

    $o.Services = @(foreach ($s in $Services) {
        $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
        if ($svc) { [pscustomobject]@{ Name = $s; Status = [string]$svc.Status; StartType = [string]$svc.StartType } }
        else      { [pscustomobject]@{ Name = $s; Status = 'NotInstalled'; StartType = '' } }
    })

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $o.LastBoot = $os.LastBootUpTime
        $o.Disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{
                Drive   = $_.DeviceID
                SizeGB  = [math]::Round($_.Size / 1GB, 1)
                FreeGB  = [math]::Round($_.FreeSpace / 1GB, 1)
                FreePct = $(if ($_.Size) { [math]::Round(100 * $_.FreeSpace / $_.Size, 1) } else { 0 })
            }
        })
    } catch { $o.CimError = $_.Exception.Message }

    try {
        $o.Shares = @(Get-SmbShare -ErrorAction Stop | Where-Object { $_.Name -in 'SYSVOL','NETLOGON' } |
                      ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.Path } })
    } catch { $o.ShareError = $_.Exception.Message }

    try {
        $o.Dfsr = @(Get-CimInstance -Namespace 'root\MicrosoftDFS' -ClassName DfsrReplicatedFolderInfo -ErrorAction Stop |
                    ForEach-Object { [pscustomobject]@{ Group = $_.ReplicationGroupName; Folder = $_.ReplicatedFolderName; State = [int]$_.State } })
    } catch { $o.DfsrError = $_.Exception.Message }

    $o.Events = @(foreach ($log in $Logs) {
        $rec = @{ Log = $log; Count = 0; Top = ''; Samples = ''; Error = $null; Missing = $false }
        try {
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1,2; StartTime = $since } -MaxEvents 2000 -ErrorAction Stop)
            $rec.Count = $ev.Count
            $grp = $ev | Group-Object Id | Sort-Object Count -Descending | Select-Object -First 5
            $rec.Top = ($grp | ForEach-Object { "$($_.Name) (x$($_.Count))" }) -join ', '
            $rec.Samples = ($grp | ForEach-Object {
                $e = $_.Group[0]
                "[$($e.Id)] $($e.ProviderName): " + ((("$($e.Message)") -split "`r?`n")[0])
            }) -join "`n"
        } catch {
            $id = "$($_.FullyQualifiedErrorId)"
            if     ($id -like 'NoMatchingEventsFound*') { }                       # zero events = good, not an error
            elseif ($id -like 'NoMatchingLogsFound*')   { $rec.Missing = $true }  # e.g. no DNS Server log
            else   { $rec.Error = $_.Exception.Message }
        }
        [pscustomobject]$rec
    })

    $o.W32tm = (& w32tm.exe /query /status 2>&1 | Out-String)

    # --- Certificates (Server Authentication / KDC Authentication, with private key)
    try {
        $now = Get-Date
        $o.Certs = @(Get-ChildItem Cert:\LocalMachine\My -ErrorAction Stop | Where-Object { $_.HasPrivateKey } | ForEach-Object {
            $ekus = @($_.EnhancedKeyUsageList | ForEach-Object { $_.ObjectId })
            $purpose = @()
            if ($ekus -contains '1.3.6.1.5.5.7.3.1') { $purpose += 'ServerAuth' }
            if ($ekus -contains '1.3.6.1.5.2.3.5')   { $purpose += 'KDCAuth' }
            if ($purpose.Count) {
                [pscustomobject]@{
                    Subject  = $_.Subject; Thumbprint = $_.Thumbprint; NotAfter = $_.NotAfter
                    DaysLeft = [math]::Floor(($_.NotAfter - $now).TotalDays); Purpose = $purpose -join ','
                }
            }
        })
    } catch { $o.CertError = $_.Exception.Message }

    # --- Pending reboot
    $reasons = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')  { $reasons += 'Component Servicing' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $reasons += 'Windows Update' }
    try {
        $act = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -ErrorAction Stop).ComputerName
        $new = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -ErrorAction Stop).ComputerName
        if ($act -ne $new) { $reasons += 'Computer rename' }
    } catch {}
    try {
        $ccm = Invoke-CimMethod -Namespace 'root\ccm\ClientSDK' -ClassName CCM_ClientUtilities -MethodName DetermineIfRebootPending -ErrorAction Stop
        if ($ccm.RebootPending -or $ccm.IsHardRebootPending) { $reasons += 'ConfigMgr' }
    } catch {}
    $o.PendingReboot = $reasons

    # --- Last successful update install (WU history, fallback Get-HotFix)
    try {
        $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
        $n = $searcher.GetTotalHistoryCount()
        if ($n -gt 0) {
            $last = @($searcher.QueryHistory(0, [math]::Min($n, 200))) |
                    Where-Object { $_.Operation -eq 1 -and $_.ResultCode -in 2,3 } |
                    Sort-Object Date -Descending | Select-Object -First 1
            if ($last) { $o.LastPatch = $last.Date.ToLocalTime(); $o.LastPatchName = $last.Title; $o.PatchSource = 'Windows Update history' }
        }
    } catch {}
    if (-not $o.ContainsKey('LastPatch')) {
        try {
            $hf = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn -and $_.InstalledOn -le (Get-Date) } |
                  Sort-Object InstalledOn -Descending | Select-Object -First 1
            if ($hf) { $o.LastPatch = $hf.InstalledOn; $o.LastPatchName = $hf.HotFixID; $o.PatchSource = 'Get-HotFix' }
        } catch { $o.PatchError = $_.Exception.Message }
    }
    [pscustomobject]$o
}
#endregion

#region ========================== CHECKS =================================

Invoke-Check 'Prerequisites' {
    foreach ($t in 'repadmin.exe','dcdiag.exe','w32tm.exe','dfsrdiag.exe') {
        $Ctx.Tools[$t] = [bool](Get-Command $t -ErrorAction SilentlyContinue)
        if (-not $Ctx.Tools[$t] -and $t -ne 'dfsrdiag.exe') {
            Add-Result 'Prerequisites' $t Error "$t not found on $env:COMPUTERNAME - install RSAT AD DS tools"
        }
    }
}

Invoke-Check 'Discovery' {
    try {
        $Ctx.Domain = Get-ADDomain -ErrorAction Stop
        $Ctx.Forest = Get-ADForest -ErrorAction Stop
        $Ctx.DCs    = @(Get-ADDomainController -Filter * -ErrorAction Stop | Sort-Object HostName)
        $Ctx.PDC    = $Ctx.Domain.PDCEmulator
        Add-Result 'Discovery' 'Domain controllers' Info ("{0} DCs in {1} (forest {2}, domain mode {3})" -f $Ctx.DCs.Count, $Ctx.Domain.DNSRoot, $Ctx.Forest.Name, $Ctx.Domain.DomainMode) `
            -Detail (($Ctx.DCs | ForEach-Object { "{0}  site={1}  GC={2}  RODC={3}  OS={4}" -f $_.HostName, $_.Site, $_.IsGlobalCatalog, $_.IsReadOnly, $_.OperatingSystem }) -join "`n")
    } catch {
        Add-Result 'Discovery' 'AD discovery' Critical "Could not query Active Directory: $($_.Exception.Message)"
    }
}

Invoke-Check 'Connectivity' {
    $ports = [ordered]@{ LDAP = 389; Kerberos = 88; SMB = 445; RPC = 135; GC = 3268; WinRM = 5985 }
    foreach ($dc in $Ctx.DCs) {
        $h = $dc.HostName
        $ping = $false
        try { $ping = Test-Connection -ComputerName $h -Count 1 -Quiet -ErrorAction Stop } catch {}
        $closed = @()
        foreach ($p in $ports.GetEnumerator()) {
            if ($p.Key -eq 'GC' -and -not $dc.IsGlobalCatalog) { continue }
            if (-not (Test-TcpPort $h $p.Value)) { $closed += $p.Key }
        }
        $coreDown = @($closed | Where-Object { $_ -ne 'WinRM' })
        $pingTxt  = $(if ($ping) { 'ping OK' } else { 'no ICMP reply' })

        if ($coreDown.Count) {
            Add-Result 'Connectivity' 'Ports' Critical "Unreachable: $($coreDown -join ', ') ($pingTxt)" -Target $h
            continue
        }
        $Ctx.Reachable.Add($h)
        if ($closed -contains 'WinRM') {
            Add-Result 'Connectivity' 'Ports' Warning "AD ports open, WinRM 5985 closed - remote checks skipped ($pingTxt)" -Target $h
        } else {
            $Ctx.WinRM.Add($h)
            Add-Result 'Connectivity' 'Ports' OK "All AD ports open ($pingTxt)" -Target $h
        }
    }
}

Invoke-Check 'Remote' {
    foreach ($h in @($Ctx.Reachable | Where-Object { $_ -notin $Ctx.WinRM })) {
        Add-Result 'Services' 'Remote collection' Error 'WinRM not reachable - services, disk, events, SYSVOL and time source not checked' -Target $h
    }
    $targets = @($Ctx.WinRM)
    if (-not $targets.Count) { return }

    $svcList = @($CoreServices + $OptionalServices)
    $logs    = @($EventLogThresholds.Keys)
    $job = Invoke-Command -ComputerName $targets -ScriptBlock $RemoteScript `
                          -ArgumentList $svcList, $Thresholds.EventLookbackHours, $logs -AsJob -ThrottleLimit 32
    $null = Wait-Job -Job $job -Timeout $Timeouts.Remote

    foreach ($child in $job.ChildJobs) {
        $h = $child.Location
        if ($child.State -eq 'Completed') {
            $data = Receive-Job -Job $child -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($data) { $Ctx.Remote[$h] = $data }
            else { Add-Result 'Services' 'Remote collection' Error 'Remote command returned no data' -Target $h }
        } elseif ($child.State -eq 'Failed') {
            Add-Result 'Services' 'Remote collection' Error "Remote session failed: $($child.JobStateInfo.Reason.Message)" -Target $h
        } else {
            Add-Result 'Services' 'Remote collection' Error "Timed out after $($Timeouts.Remote)s (state: $($child.State))" -Target $h
        }
    }
    $job | Stop-Job -PassThru | Remove-Job -Force -ErrorAction SilentlyContinue

    $hrs = $Thresholds.EventLookbackHours
    foreach ($h in @($Ctx.Remote.Keys)) {
        $r = $Ctx.Remote[$h]

        # --- Services
        $bad = @($r.Services | Where-Object { $_.Status -ne 'Running' -and -not ($_.Status -eq 'NotInstalled' -and $_.Name -in $OptionalServices) })
        $dnsSvc = $r.Services | Where-Object Name -eq 'DNS'
        $note = $(if ($dnsSvc -and $dnsSvc.Status -eq 'NotInstalled') { ' (DNS role not installed)' } else { '' })
        if ($bad.Count) {
            Add-Result 'Services' 'AD services' Critical ("Not running: " + (($bad | ForEach-Object { "$($_.Name) [$($_.Status)]" }) -join ', ')) -Target $h
        } else {
            Add-Result 'Services' 'AD services' OK "All $(@($r.Services | Where-Object Status -eq 'Running').Count) monitored services running$note" -Target $h
        }

        # --- Disk + uptime
        if ($r.PSObject.Properties['CimError'] -and $r.CimError) {
            Add-Result 'Disk' 'Free space' Error "CIM query failed: $($r.CimError)" -Target $h
        } else {
            $disks = @($r.Disks)
            $st  = Get-WorstStatus @($disks | ForEach-Object { Get-ThresholdStatus $_.FreePct $Thresholds.DiskFreeWarnPct $Thresholds.DiskFreeCritPct -LowerIsWorse })
            $msg = ($disks | ForEach-Object { "$($_.Drive) $($_.FreePct)% free ($($_.FreeGB) of $($_.SizeGB) GB)" }) -join '; '
            Add-Result 'Disk' 'Free space' $st $msg -Target $h

            if ($r.LastBoot) {
                $days = [math]::Round(((Get-Date) - [datetime]$r.LastBoot).TotalDays, 1)
                $st = $(if ($days -ge $Thresholds.UptimeWarnDays) { 'Warning' } elseif ($days -lt 1) { 'Info' } else { 'OK' })
                $msg = $(if ($days -lt 1) { "Rebooted in the last 24h ($([datetime]$r.LastBoot))" } else { "Up $days days" })
                Add-Result 'Uptime' 'Last boot' $st $msg -Target $h
            }
        }

        # --- SYSVOL / NETLOGON shares
        if ($r.PSObject.Properties['ShareError'] -and $r.ShareError) {
            Add-Result 'SYSVOL' 'Shares' Error "Share query failed: $($r.ShareError)" -Target $h
        } else {
            $names = @($r.Shares | ForEach-Object Name)
            $missing = @('SYSVOL','NETLOGON' | Where-Object { $_ -notin $names })
            if ($missing.Count) { Add-Result 'SYSVOL' 'Shares' Critical "Missing share(s): $($missing -join ', ') - DC not advertising (check DFSR initial sync)" -Target $h }
            else                { Add-Result 'SYSVOL' 'Shares' OK 'SYSVOL and NETLOGON shared' -Target $h }
        }

        # --- DFSR SYSVOL state
        if ($r.PSObject.Properties['DfsrError'] -and $r.DfsrError) {
            Add-Result 'SYSVOL' 'DFSR state' Warning "Could not read DFSR WMI (SYSVOL still on FRS?): $($r.DfsrError)" -Target $h
        } else {
            $sv = @($r.Dfsr | Where-Object { $_.Folder -eq 'SYSVOL Share' })
            if (-not $sv.Count) {
                Add-Result 'SYSVOL' 'DFSR state' Warning 'No DFSR "SYSVOL Share" folder found - SYSVOL may still use FRS' -Target $h
            } else {
                $state = [int]$sv[0].State
                $st = switch ($state) { 4 { 'OK' } 5 { 'Critical' } default { 'Warning' } }
                Add-Result 'SYSVOL' 'DFSR state' $st "SYSVOL replicated folder state: $($DfsrStateText[$state]) ($state)" -Target $h
            }
        }

        # --- Event logs
        foreach ($e in @($r.Events)) {
            if ($e.Missing) { continue }
            if ($e.Error) { Add-Result 'Events' "$($e.Log) log" Error "Could not read log: $($e.Error)" -Target $h; continue }
            $thr = $EventLogThresholds[$e.Log]
            $st  = $(if ($e.Count -eq 0) { 'OK' } elseif ($e.Count -ge $thr) { 'Warning' } else { 'Info' })
            $msg = $(if ($e.Count -eq 0) { "No errors in last ${hrs}h" } else { "$($e.Count) error/critical events in last ${hrs}h. Top IDs: $($e.Top)" })
            Add-Result 'Events' "$($e.Log) log" $st $msg -Target $h -Detail $e.Samples
        }

        # --- Time source
        $w = "$($r.W32tm)"
        $src = $null; if ($w -match 'Source:\s*(.+)') { $src = $Matches[1].Trim() }
        $isPdc = ($h -ieq $Ctx.PDC)
        if (-not $src) {
            Add-Result 'Time' 'Time source' Error 'Could not parse w32tm /query /status' -Target $h -Detail $w
        } elseif ($w -match 'Leap Indicator:\s*3') {
            Add-Result 'Time' 'Time source' Critical "W32Time reports NOT synchronised (Leap Indicator 3), source: $src" -Target $h -Detail $w
        } elseif ($src -match 'Local CMOS Clock|Free-running System Clock') {
            $why = $(if ($isPdc) { 'PDC is not syncing from an external NTP source' } else { 'DC is not syncing from the domain hierarchy' })
            Add-Result 'Time' 'Time source' Warning "$why (source: $src)" -Target $h -Detail $w
        } elseif ($src -match 'VM IC Time Synchronization Provider') {
            Add-Result 'Time' 'Time source' Warning 'Syncing from Hyper-V host - disable VMICTimeProvider on DCs' -Target $h -Detail $w
        } else {
            Add-Result 'Time' 'Time source' OK "Source: $src" -Target $h
        }

        # --- Certificates: judge the best (latest-expiring) cert per purpose, so a renewed
        #     cert sitting next to its old expiring predecessor does not raise a false alarm
        if ($r.PSObject.Properties['CertError'] -and $r.CertError) {
            Add-Result 'Certs' 'DC certificates' Error "Certificate store read failed: $($r.CertError)" -Target $h
        } else {
            $certs = @($r.Certs | Where-Object { $_ })
            if (-not $certs.Count) {
                Add-Result 'Certs' 'DC certificates' Info 'No Server/KDC Authentication certificate - LDAPS and smart-card logon unavailable on this DC' -Target $h
            } else {
                $statuses = @(); $msgs = @()
                foreach ($purpose in 'ServerAuth','KDCAuth') {
                    $best = $certs | Where-Object { $_.Purpose -match $purpose } | Sort-Object NotAfter -Descending | Select-Object -First 1
                    if (-not $best) { continue }
                    $statuses += (Get-ThresholdStatus $best.DaysLeft $Thresholds.CertWarnDays $Thresholds.CertCritDays -LowerIsWorse)
                    $msgs += $(if ($best.DaysLeft -lt 0) { "$purpose EXPIRED $(([datetime]$best.NotAfter).ToString('yyyy-MM-dd'))" } else { "$purpose expires in $($best.DaysLeft)d" })
                }
                $expiredOld = @($certs | Where-Object { $_.DaysLeft -lt 0 }).Count
                $detail = ($certs | Sort-Object NotAfter | ForEach-Object { "{0,-14} {1:yyyy-MM-dd} ({2}d)  {3}  {4}" -f $_.Purpose, [datetime]$_.NotAfter, $_.DaysLeft, $_.Thumbprint, $_.Subject }) -join "`n"
                $msg = $msgs -join '; '
                if ($expiredOld) { $msg += " ($expiredOld expired cert(s) still in store - consider cleanup)" }
                Add-Result 'Certs' 'DC certificates' (Get-WorstStatus $statuses) $msg -Target $h -Detail $detail
            }
        }

        # --- Pending reboot + patch age
        $pend = @($r.PendingReboot | Where-Object { $_ })
        if ($pend.Count) { Add-Result 'Patching' 'Pending reboot' Warning "Reboot pending: $($pend -join ', ')" -Target $h }
        else             { Add-Result 'Patching' 'Pending reboot' OK 'No reboot pending' -Target $h }

        if ($r.PSObject.Properties['LastPatch'] -and $r.LastPatch) {
            $pd = [math]::Floor(((Get-Date) - [datetime]$r.LastPatch).TotalDays)
            $st = Get-ThresholdStatus $pd $Thresholds.PatchWarnDays $Thresholds.PatchCritDays
            Add-Result 'Patching' 'Last update installed' $st "$pd days ago ($(([datetime]$r.LastPatch).ToString('yyyy-MM-dd')))" -Target $h `
                -Detail "$($r.LastPatchName)  [source: $($r.PatchSource)]"
        } else {
            $why = $(if ($r.PSObject.Properties['PatchError']) { $r.PatchError } else { 'no install history found' })
            Add-Result 'Patching' 'Last update installed' Error "Could not determine last patch date: $why" -Target $h
        }
    }
}

Invoke-Check 'Replication' {
    if (-not $Ctx.Tools['repadmin.exe'] -or -not $Ctx.DCs.Count) { return }

    $sum = Invoke-Native 'repadmin.exe' '/replsummary' $Timeouts.Repadmin
    Add-Raw 'repadmin /replsummary' $sum.Output

    $res = Invoke-Native 'repadmin.exe' '/showrepl * /csv' $Timeouts.Repadmin
    Add-Raw 'repadmin /showrepl * /csv' $res.Output
    if ($res.Failed) { Add-Result 'Replication' 'repadmin /showrepl' Error $res.Error; return }

    $allLines = $res.Output -split "`r?`n"
    $csvLines = @($allLines | Where-Object { $_ -match '^showrepl_' })
    if ($csvLines.Count -lt 2) {
        Add-Result 'Replication' 'repadmin /showrepl' Error "No replication data returned (exit $($res.ExitCode))" -Detail $res.Output
        return
    }
    $rows   = @($csvLines | ConvertFrom-Csv)
    $info   = @($rows | Where-Object { $_.showrepl_COLUMNS -eq 'showrepl_INFO' })
    $other  = @($allLines | Where-Object { $_ -and $_ -notmatch '^showrepl_' -and $_ -match 'error|fail' })

    $now = Get-Date
    $linkIssues = @()
    foreach ($row in $info) {
        $fails  = 0; [int]::TryParse("$($row.'Number of Failures')", [ref]$fails) | Out-Null
        $code   = 0; [int]::TryParse("$($row.'Last Failure Status')", [ref]$code) | Out-Null
        $lastOk = ConvertTo-DateSafe $row.'Last Success Time'
        $ageH   = $(if ($lastOk) { [math]::Round(($now - $lastOk).TotalHours, 1) } else { $null })
        $st = 'OK'; $why = ''
        if ($fails -gt 0) {
            $st = 'Critical'
            $txt = $(if ($ReplErrorText.ContainsKey($code)) { $ReplErrorText[$code] } else { 'see repadmin output' })
            $why = "$fails consecutive failure(s), error $code ($txt)"
        } elseif ($null -eq $ageH) {
            $st = 'Warning'; $why = 'never replicated successfully / unparseable time'
        } elseif ($ageH -ge $Thresholds.ReplLastSuccessCritHrs) {
            $st = 'Critical'; $why = "last success ${ageH}h ago"
        } elseif ($ageH -ge $Thresholds.ReplLastSuccessWarnHrs) {
            $st = 'Warning'; $why = "last success ${ageH}h ago"
        }
        $linkIssues += [pscustomobject]@{
            Dest = "$($row.'Destination DSA')"; Src = "$($row.'Source DSA')"; NC = "$($row.'Naming Context')"
            Status = $st; Why = $why
        }
    }

    foreach ($dc in $Ctx.DCs) {
        $short = ($dc.HostName -split '\.')[0]
        $mine  = @($linkIssues | Where-Object { $_.Dest -ieq $short })
        if (-not $mine.Count) {
            if ($dc.HostName -in $Ctx.Reachable) {
                Add-Result 'Replication' 'Inbound replication' Error 'No inbound replication data returned for this DC' -Target $dc.HostName
            }
            continue
        }
        $bad = @($mine | Where-Object { $_.Status -ne 'OK' })
        if ($bad.Count) {
            $st = Get-WorstStatus @($bad | ForEach-Object Status)
            $detail = ($bad | ForEach-Object { "$($_.Src) -> $($_.Dest)  [$($_.NC)]  $($_.Why)" }) -join "`n"
            Add-Result 'Replication' 'Inbound replication' $st "$($bad.Count) of $($mine.Count) inbound links unhealthy" -Target $dc.HostName -Detail $detail
        } else {
            Add-Result 'Replication' 'Inbound replication' OK "All $($mine.Count) inbound links healthy" -Target $dc.HostName
        }
    }

    $badAll = @($linkIssues | Where-Object Status -ne 'OK')
    $st = $(if ($badAll.Count) { Get-WorstStatus @($badAll | ForEach-Object Status) } elseif ($other.Count) { 'Warning' } else { 'OK' })
    $msg = "$($linkIssues.Count) replication links, $($badAll.Count) unhealthy"
    if ($other.Count) { $msg += "; repadmin reported $($other.Count) error line(s)" }
    Add-Result 'Replication' 'Forest replication summary' $st $msg -Detail ($other -join "`n")
}

Invoke-Check 'Backup' {
    if (-not $Ctx.Tools['repadmin.exe'] -or -not $Ctx.PDC) { return }
    $res = Invoke-Native 'repadmin.exe' "/showbackup $($Ctx.PDC)" $Timeouts.Repadmin
    Add-Raw 'repadmin /showbackup' $res.Output
    if ($res.Failed) { Add-Result 'Backup' 'Last AD backup' Error $res.Error; return }

    $ncs = [ordered]@{}; $cur = $null
    foreach ($line in ($res.Output -split "`r?`n")) {
        if ($line -match '^\s*((?:CN|DC)=\S.*)$') { $cur = $Matches[1].Trim(); $ncs[$cur] = $null; continue }
        if ($cur -and $line -match 'dSASignature' -and $line -match '(\d{1,4}[-/.]\d{1,2}[-/.]\d{1,4}\s+\d{1,2}:\d{2}:\d{2})') {
            $ncs[$cur] = ConvertTo-DateSafe $Matches[1]
        }
    }
    if (-not $ncs.Count) { Add-Result 'Backup' 'Last AD backup' Error 'Could not parse repadmin /showbackup output' -Detail $res.Output; return }

    $lines = @(); $statuses = @()
    foreach ($k in $ncs.Keys) {
        $dt = $ncs[$k]
        if (-not $dt) { $statuses += 'Critical'; $lines += "$k : NO BACKUP RECORDED"; continue }
        $age = [math]::Round(((Get-Date) - $dt).TotalDays, 1)
        $statuses += (Get-ThresholdStatus $age $Thresholds.BackupWarnDays $Thresholds.BackupCritDays)
        $lines += "$k : $dt ($age days ago)"
    }
    $st = Get-WorstStatus $statuses
    $msg = $(if ($st -eq 'OK') { "All $($ncs.Count) naming contexts backed up within $($Thresholds.BackupWarnDays) days" } else { "Backup overdue for $(@($statuses | Where-Object { $_ -ne 'OK' }).Count) naming context(s)" })
    Add-Result 'Backup' 'Last AD backup' $st $msg -Detail ($lines -join "`n")
}

Invoke-Check 'DCDiag' {
    if ($SkipDcDiag -or -not $Ctx.Tools['dcdiag.exe'] -or -not $Ctx.Reachable.Count) { return }

    $jobs = @{}
    foreach ($h in $Ctx.Reachable) {
        $jobs["$h|core"] = @{ File = 'dcdiag.exe'; Args = "/s:$h" }
        $jobs["$h|dns"]  = @{ File = 'dcdiag.exe'; Args = "/s:$h /test:dns" }
    }
    $out = Invoke-NativeBatch $jobs $Timeouts.DcDiag

    foreach ($h in $Ctx.Reachable) {
        $short = ($h -split '\.')[0]

        # ---- core dcdiag
        $r = $out["$h|core"]
        Add-Raw "dcdiag /s:$h" $r.Output
        if ($r.Failed) {
            Add-Result 'DCDiag' 'dcdiag' Error $r.Error -Target $h
        } else {
            $failed = @([regex]::Matches($r.Output, '\.{3,}\s*\S+\s+failed test\s+(\S+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            $passed = @([regex]::Matches($r.Output, '\.{3,}\s*\S+\s+passed test\s+(\S+)')).Count
            if (-not $failed.Count -and $passed -eq 0) {
                Add-Result 'DCDiag' 'dcdiag' Error 'dcdiag produced no test results (bind/connection failure?)' -Target $h -Detail $r.Output
            } elseif ($failed.Count) {
                $hard = @($failed | Where-Object { $_ -notin $DcDiagWarnOnlyTests })
                $st   = $(if ($hard.Count) { 'Critical' } else { 'Warning' })
                $detail = @()
                foreach ($chunk in ($r.Output -split 'Starting test:\s*')) {
                    $name = ($chunk.Trim() -split '\s+')[0]
                    if ($name -and $name -in $failed -and $chunk -match "failed test\s+$([regex]::Escape($name))") {
                        $detail += (($chunk -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 12) -join "`n"
                    }
                }
                Add-Result 'DCDiag' 'dcdiag' $st "Failed: $($failed -join ', ') ($passed passed)" -Target $h -Detail ($detail -join "`n---`n")
            } else {
                Add-Result 'DCDiag' 'dcdiag' OK "All $passed tests passed" -Target $h
            }
        }

        # ---- dcdiag DNS (sub-test aware)
        $r = $out["$h|dns"]
        Add-Raw "dcdiag /s:$h /test:dns" $r.Output
        if ($r.Failed) { Add-Result 'DNS' 'dcdiag DNS' Error $r.Error -Target $h; continue }

        $lines = $r.Output -split "`r?`n"
        $hdr = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*Auth\s+Basc') { $hdr = $i; break } }
        $sub = $null
        if ($hdr -ge 0) {
            $cols = $lines[$hdr].Trim() -split '\s+'
            for ($j = $hdr + 1; $j -lt $lines.Count; $j++) {
                $t = $lines[$j].Trim() -split '\s+'
                if ($t.Count -eq ($cols.Count + 1) -and $t[0] -ieq $short) {
                    $sub = [ordered]@{}; for ($k = 0; $k -lt $cols.Count; $k++) { $sub[$cols[$k]] = $t[$k + 1] }
                    break
                }
            }
        }
        if ($sub) {
            $critCols = @('Auth','Basc','RReg')
            $fails = @($sub.Keys | Where-Object { $sub[$_] -eq 'FAIL' })
            $warns = @($sub.Keys | Where-Object { $sub[$_] -eq 'WARN' })
            $summary = ($sub.Keys | ForEach-Object { "$_=$($sub[$_])" }) -join ' '
            if (@($fails | Where-Object { $_ -in $critCols }).Count) { $st = 'Critical' }
            elseif ($fails.Count -or $warns.Count)                   { $st = 'Warning' }
            else                                                     { $st = 'OK' }
            $msg = $(if ($st -eq 'OK') { "All DNS sub-tests passed ($summary)" } else { "FAIL: $($fails -join ',') WARN: $($warns -join ',') ($summary)" })
            Add-Result 'DNS' 'dcdiag DNS' $st $msg -Target $h
        } elseif ($r.Output -match 'failed test DNS') {
            Add-Result 'DNS' 'dcdiag DNS' Warning 'dcdiag DNS test failed (summary table not parseable)' -Target $h
        } elseif ($r.Output -match 'passed test DNS') {
            Add-Result 'DNS' 'dcdiag DNS' OK 'dcdiag DNS test passed' -Target $h
        } else {
            Add-Result 'DNS' 'dcdiag DNS' Error 'dcdiag DNS produced no result' -Target $h
        }
    }
}

Invoke-Check 'DNS' {
    if (-not $Ctx.Domain -or -not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) { return }
    $srvName  = "_ldap._tcp.dc._msdcs.$($Ctx.Domain.DNSRoot)"
    $expected = @($Ctx.DCs | Where-Object { -not $_.IsReadOnly } | ForEach-Object { $_.HostName.ToLower() })
    $hasDnsModule = [bool](Get-Module -ListAvailable -Name DnsServer)

    foreach ($h in $Ctx.Reachable) {
        $r = $Ctx.Remote[$h]
        if ($r) {
            $dnsSvc = $r.Services | Where-Object Name -eq 'DNS'
            if ($dnsSvc -and $dnsSvc.Status -eq 'NotInstalled') { Add-Result 'DNS' 'Resolution' Info 'Not a DNS server' -Target $h; continue }
        }
        try {
            $ans = @(Resolve-DnsName -Name $srvName -Type SRV -Server $h -DnsOnly -QuickTimeout -ErrorAction Stop)
            $targets = @($ans | Where-Object { $_.PSObject.Properties['NameTarget'] } | ForEach-Object { "$($_.NameTarget)".TrimEnd('.').ToLower() })
            $missing = @($expected | Where-Object { $_ -notin $targets })
            if ($missing.Count) {
                Add-Result 'DNS' 'DC locator SRV' Warning "Missing SRV records for: $(($missing | ForEach-Object { Get-ShortName $_ }) -join ', ')" -Target $h
            } else {
                Add-Result 'DNS' 'DC locator SRV' OK "All $($expected.Count) writable DCs registered" -Target $h
            }
        } catch {
            Add-Result 'DNS' 'DC locator SRV' Critical "SRV lookup failed: $($_.Exception.Message)" -Target $h
        }
        try {
            $null = Resolve-DnsName -Name $ExternalTestName -Server $h -DnsOnly -QuickTimeout -ErrorAction Stop
            Add-Result 'DNS' 'External resolution' OK "Resolved $ExternalTestName" -Target $h
        } catch {
            Add-Result 'DNS' 'External resolution' Warning "Cannot resolve $ExternalTestName (forwarders/root hints): $($_.Exception.Message)" -Target $h
        }
        if ($hasDnsModule) {
            try {
                $fw = Get-DnsServerForwarder -ComputerName $h -ErrorAction Stop
                Add-Raw "DNS forwarders - $h" (($fw | Select-Object IPAddress, UseRootHint, Timeout | Format-List | Out-String))
            } catch { Add-Raw "DNS forwarders - $h" "Query failed: $($_.Exception.Message)" }
        }
    }
}

Invoke-Check 'Time' {
    if (-not $Ctx.Tools['w32tm.exe'] -or -not $Ctx.Reachable.Count) { return }
    $res = Invoke-Native 'w32tm.exe' "/monitor /computers:$($Ctx.Reachable -join ',') /nowarn" $Timeouts.W32tmMonitor
    Add-Raw 'w32tm /monitor' $res.Output
    if ($res.Failed) { Add-Result 'Time' 'Offset vs PDC' Error $res.Error; return }

    $map = @{}; $cur = $null
    foreach ($line in ($res.Output -split "`r?`n")) {
        if ($line -match '^(\S+?)(?:\s+\*\*\*\s*PDC\s*\*\*\*)?\s*\[') { $cur = $Matches[1].ToLower(); $map[$cur] = @{ Offset = $null; Error = $null; Stratum = $null }; continue }
        if (-not $cur) { continue }
        if     ($line -match 'NTP:\s*([+-]?\d+(?:[.,]\d+)?)s offset') { $map[$cur].Offset  = [double]($Matches[1] -replace ',', '.') }
        elseif ($line -match 'NTP:\s*error\s*(.*)')                  { $map[$cur].Error   = $Matches[1].Trim() }
        elseif ($line -match 'Stratum:\s*(\d+)')                      { $map[$cur].Stratum = [int]$Matches[1] }
    }
    foreach ($h in $Ctx.Reachable) {
        $m = $map[$h.ToLower()]; if (-not $m) { $m = $map[(Get-ShortName $h).ToLower()] }
        if (-not $m)          { Add-Result 'Time' 'Offset vs PDC' Error 'Not present in w32tm /monitor output' -Target $h; continue }
        if ($m.Error)         { Add-Result 'Time' 'Offset vs PDC' Warning "NTP query failed: $($m.Error)" -Target $h; continue }
        if ($null -eq $m.Offset) { Add-Result 'Time' 'Offset vs PDC' Error 'Could not parse offset' -Target $h; continue }
        $abs = [math]::Abs($m.Offset)
        $st  = Get-ThresholdStatus $abs $Thresholds.TimeOffsetWarnSec $Thresholds.TimeOffsetCritSec
        if ($st -eq 'OK' -and $m.Stratum -and $m.Stratum -gt $Thresholds.MaxStratum) { $st = 'Warning' }
        Add-Result 'Time' 'Offset vs PDC' $st ("Offset {0:+0.000;-0.000}s, stratum {1}" -f $m.Offset, $m.Stratum) -Target $h
    }
}

Invoke-Check 'SYSVOL backlog' {
    if ($SkipDfsrBacklog -or -not $Ctx.PDC) { return }
    if (-not $Ctx.Tools['dfsrdiag.exe']) {
        Add-Result 'SYSVOL' 'DFSR backlog' Info 'dfsrdiag.exe not installed on this host (Install-WindowsFeature RSAT-DFS-Mgmt-Con) - backlog not checked'
        return
    }
    $others = @($Ctx.Reachable | Where-Object { $_ -ine $Ctx.PDC })
    if (-not $others.Count) { return }
    $base = '/rgname:"Domain System Volume" /rfname:"SYSVOL Share"'
    $jobs = @{}
    foreach ($h in $others) {
        $jobs["$h|out"] = @{ File = 'dfsrdiag.exe'; Args = "backlog $base /smem:$($Ctx.PDC) /rmem:$h" }
        $jobs["$h|in"]  = @{ File = 'dfsrdiag.exe'; Args = "backlog $base /smem:$h /rmem:$($Ctx.PDC)" }
    }
    $out = Invoke-NativeBatch $jobs $Timeouts.Dfsrdiag
    foreach ($h in $others) {
        $vals = @{}
        foreach ($dir in 'out','in') {
            $r = $out["$h|$dir"]
            Add-Raw "dfsrdiag backlog ($dir) $h" $r.Output
            if     ($r.Failed)                                     { $vals[$dir] = $null }
            elseif ($r.Output -match 'Backlog File Count:\s*(\d+)') { $vals[$dir] = [int]$Matches[1] }
            elseif ($r.Output -match 'No Backlog')                  { $vals[$dir] = 0 }
            else                                                    { $vals[$dir] = $null }
        }
        if ($null -eq $vals.out -or $null -eq $vals.in) {
            Add-Result 'SYSVOL' 'DFSR backlog' Error 'dfsrdiag backlog failed or unparseable (see attached report)' -Target $h
            continue
        }
        $st = Get-ThresholdStatus ([math]::Max($vals.out, $vals.in)) $Thresholds.DfsrBacklogWarn $Thresholds.DfsrBacklogCrit
        Add-Result 'SYSVOL' 'DFSR backlog' $st "PDC to DC: $($vals.out) files, DC to PDC: $($vals.in) files" -Target $h
    }
}

Invoke-Check 'FSMO' {
    if (-not $Ctx.Domain) { return }
    $roles = [ordered]@{
        'PDC Emulator'          = $Ctx.Domain.PDCEmulator
        'RID Master'            = $Ctx.Domain.RIDMaster
        'Infrastructure Master' = $Ctx.Domain.InfrastructureMaster
        'Schema Master'         = $Ctx.Forest.SchemaMaster
        'Domain Naming Master'  = $Ctx.Forest.DomainNamingMaster
    }
    $down = @(); $lines = @()
    foreach ($k in $roles.Keys) {
        $holder = $roles[$k]
        $ok = ($holder -in $Ctx.Reachable) -or (Test-TcpPort $holder 389)
        $lines += "{0,-22} {1}  {2}" -f $k, $holder, $(if ($ok) { 'reachable' } else { 'UNREACHABLE' })
        if (-not $ok) { $down += "$k ($holder)" }
    }
    if ($down.Count) { Add-Result 'FSMO' 'Role holders' Critical "Unreachable: $($down -join '; ')" -Detail ($lines -join "`n") }
    else             { Add-Result 'FSMO' 'Role holders' OK 'All 5 FSMO role holders reachable' -Detail ($lines -join "`n") }
}

Invoke-Check 'Accounts' {
    if (-not $Ctx.Domain) { return }

    # Inactive users (includes enabled accounts that have never logged on and are older than the threshold)
    $cut = (Get-Date).AddDays(-$Thresholds.InactiveUserDays)
    $users = @(Get-ADUser -Filter { Enabled -eq $true } -Properties LastLogonDate, whenCreated -ErrorAction Stop)
    $inactive = @($users | Where-Object { ($_.LastLogonDate -and $_.LastLogonDate -lt $cut) -or (-not $_.LastLogonDate -and $_.whenCreated -lt $cut) } |
                  Sort-Object LastLogonDate)
    $csv = Join-Path $ReportRoot "InactiveUsers_$TodayTag.csv"
    if ($inactive.Count) { $inactive | Select-Object SamAccountName, Name, LastLogonDate, whenCreated, DistinguishedName | Export-Csv $csv -NoTypeInformation }
    Add-Result 'Accounts' 'Inactive users' $(if ($inactive.Count) { 'Info' } else { 'OK' }) `
        "$($inactive.Count) enabled users inactive > $($Thresholds.InactiveUserDays) days (of $($users.Count))" `
        -Detail $(if ($inactive.Count) { "Full list: $csv`n" + (($inactive | Select-Object -First 25 | ForEach-Object { "{0,-25} last logon: {1}" -f $_.SamAccountName, $(if ($_.LastLogonDate) { $_.LastLogonDate } else { 'never' }) }) -join "`n") } else { '' })

    # Stale computers
    $cut = (Get-Date).AddDays(-$Thresholds.StaleComputerDays)
    $comps = @(Get-ADComputer -Filter { Enabled -eq $true } -Properties LastLogonDate, whenCreated -ErrorAction Stop)
    $stale = @($comps | Where-Object { ($_.LastLogonDate -and $_.LastLogonDate -lt $cut) -or (-not $_.LastLogonDate -and $_.whenCreated -lt $cut) } |
               Sort-Object LastLogonDate)
    $csv = Join-Path $ReportRoot "StaleComputers_$TodayTag.csv"
    if ($stale.Count) { $stale | Select-Object Name, LastLogonDate, whenCreated, DistinguishedName | Export-Csv $csv -NoTypeInformation }
    Add-Result 'Accounts' 'Stale computers' $(if ($stale.Count) { 'Info' } else { 'OK' }) `
        "$($stale.Count) enabled computers inactive > $($Thresholds.StaleComputerDays) days (of $($comps.Count))" `
        -Detail $(if ($stale.Count) { "Full list: $csv" } else { '' })

    # Lockouts
    $locked = @(Search-ADAccount -LockedOut -UsersOnly -ErrorAction Stop)
    $st = $(if ($locked.Count -ge $Thresholds.LockoutWarnCount) { 'Warning' } elseif ($locked.Count) { 'Info' } else { 'OK' })
    Add-Result 'Accounts' 'Locked-out accounts' $st "$($locked.Count) accounts currently locked out" `
        -Detail (($locked | Select-Object -First 50 | ForEach-Object { $_.SamAccountName }) -join ', ')

    # krbtgt password age
    $k = Get-ADUser krbtgt -Properties PasswordLastSet -ErrorAction Stop
    $age = [math]::Round(((Get-Date) - $k.PasswordLastSet).TotalDays)
    Add-Result 'Accounts' 'krbtgt password age' $(if ($age -gt $Thresholds.KrbtgtPwdWarnDays) { 'Warning' } else { 'OK' }) "Last reset $age days ago ($($k.PasswordLastSet.ToString('yyyy-MM-dd')))"

    # AD Recycle Bin
    $rb = Get-ADOptionalFeature -Filter "Name -eq 'Recycle Bin Feature'" -ErrorAction Stop
    if (@($rb.EnabledScopes).Count) { Add-Result 'Accounts' 'AD Recycle Bin' OK 'Enabled' }
    else                            { Add-Result 'Accounts' 'AD Recycle Bin' Warning 'Not enabled - deleted objects cannot be restored easily' }
}

Invoke-Check 'Privileged' {
    if (-not $Ctx.Domain) { return }
    $changeLog = Join-Path $BaselineDir 'PrivilegedGroupChanges.csv'
    foreach ($g in $PrivGroups) {
        $baseFile = Join-Path $BaselineDir (($g -replace '[^\w\-]', '_') + '.json')
        try { $grp = Get-ADGroup -Identity $g -ErrorAction Stop }
        catch { Add-Result 'Privileged' $g Info 'Group not found in this domain (forest-root group?)'; continue }

        $note = ''
        try {
            $members = @(Get-ADGroupMember -Identity $grp -Recursive -ErrorAction Stop |
                         ForEach-Object { if ($_.SamAccountName) { $_.SamAccountName } else { $_.Name } })
        } catch {
            $members = @((Get-ADGroup $grp -Properties Member).Member | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' })
            $note = " (direct members only - recursive lookup failed: $($_.Exception.Message))"
        }
        $members = @($members | Sort-Object -Unique)

        if (-not (Test-Path $baseFile)) {
            @{ Group = $g; Since = (Get-Date).ToString('s'); Members = $members } | ConvertTo-Json | Set-Content $baseFile -Encoding UTF8
            Add-Result 'Privileged' $g Info "Baseline created ($($members.Count) members)$note" -Detail ($members -join ', ')
            continue
        }
        $base    = Get-Content $baseFile -Raw | ConvertFrom-Json
        $old     = @($base.Members | Where-Object { $_ })
        $added   = @($members | Where-Object { $_ -notin $old })
        $removed = @($old     | Where-Object { $_ -notin $members })

        if ($added.Count -or $removed.Count) {
            $msg = @()
            if ($added.Count)   { $msg += "ADDED: $($added -join ', ')" }
            if ($removed.Count) { $msg += "REMOVED: $($removed -join ', ')" }
            Add-Result 'Privileged' $g $PrivChangeStatus (($msg -join ' | ') + " (since $($base.Since))$note") -Detail "Current members: $($members -join ', ')"
            $stamp = Get-Date -Format 's'
            @($added | ForEach-Object { [pscustomobject]@{ Date = $stamp; Group = $g; Change = 'Added'; Member = $_ } }) +
            @($removed | ForEach-Object { [pscustomobject]@{ Date = $stamp; Group = $g; Change = 'Removed'; Member = $_ } }) |
                Export-Csv $changeLog -Append -NoTypeInformation
            @{ Group = $g; Since = $stamp; Members = $members } | ConvertTo-Json | Set-Content $baseFile -Encoding UTF8
        } else {
            Add-Result 'Privileged' $g OK "$($members.Count) members, unchanged since $($base.Since)$note" -Detail ($members -join ', ')
        }
    }
}

Invoke-Check 'Group Policy' {
    if (-not $Ctx.Domain) { return }
    if (-not (Get-Module -ListAvailable -Name GroupPolicy)) {
        Add-Result 'Group Policy' 'GPO health' Info 'GroupPolicy module not installed on this host (RSAT GPMC) - not checked'
        return
    }
    Import-Module GroupPolicy -ErrorAction Stop
    $dom  = $Ctx.Domain.DNSRoot
    $pdc  = $Ctx.PDC
    $gpos = @(Get-GPO -All -Domain $dom -Server $pdc -ErrorAction Stop)

    # SYSVOL policy folders on the PDC (authoritative copy)
    $polPath = "\\$pdc\SYSVOL\$dom\Policies"
    $folders = @(Get-ChildItem -Path $polPath -Directory -ErrorAction Stop |
                 Where-Object { $_.Name -match '^\{[0-9A-Fa-f\-]{36}\}$' } | ForEach-Object { $_.Name.ToUpper() })
    $ids = @($gpos | ForEach-Object { "{$($_.Id)}".ToUpper() })

    # 1. AD vs SYSVOL version mismatch (half-replicated or broken edits)
    $mismatch = @($gpos | Where-Object {
        $_.Computer.DSVersion -ne $_.Computer.SysvolVersion -or $_.User.DSVersion -ne $_.User.SysvolVersion
    })
    if ($mismatch.Count) {
        Add-Result 'Group Policy' 'AD/SYSVOL version' Warning "$($mismatch.Count) GPO(s) with AD vs SYSVOL version mismatch" `
            -Detail (($mismatch | ForEach-Object { "{0}  Computer AD/SYSVOL={1}/{2}  User AD/SYSVOL={3}/{4}" -f $_.DisplayName, $_.Computer.DSVersion, $_.Computer.SysvolVersion, $_.User.DSVersion, $_.User.SysvolVersion }) -join "`n")
    } else {
        Add-Result 'Group Policy' 'AD/SYSVOL version' OK "All $($gpos.Count) GPOs consistent between AD and SYSVOL"
    }

    # 2. GPO in AD with no SYSVOL folder (cannot apply)
    $noFolder = @($gpos | Where-Object { "{$($_.Id)}".ToUpper() -notin $folders })
    if ($noFolder.Count) {
        Add-Result 'Group Policy' 'Missing SYSVOL folder' Critical "$($noFolder.Count) GPO(s) exist in AD but have no SYSVOL folder" `
            -Detail (($noFolder | ForEach-Object { "$($_.DisplayName)  {$($_.Id)}" }) -join "`n")
    } else {
        Add-Result 'Group Policy' 'Missing SYSVOL folder' OK 'Every GPO has a SYSVOL folder'
    }

    # 3. Orphaned SYSVOL folders (no matching GPO in AD)
    $orphans = @($folders | Where-Object { $_ -notin $ids })
    Add-Result 'Group Policy' 'Orphaned SYSVOL folders' $(if ($orphans.Count) { 'Info' } else { 'OK' }) `
        $(if ($orphans.Count) { "$($orphans.Count) SYSVOL policy folder(s) with no GPO in AD - safe to archive/remove" } else { 'None' }) `
        -Detail ($orphans -join "`n")

    # 4. Unlinked GPOs (gPLink on domain root, OUs and sites)
    $linked = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $linkObjs = @(Get-ADObject -LDAPFilter '(gPLink=*)' -SearchBase $Ctx.Domain.DistinguishedName -Properties gPLink -Server $pdc -ErrorAction Stop)
    try {
        $cfg = (Get-ADRootDSE -Server $pdc).configurationNamingContext
        $linkObjs += @(Get-ADObject -LDAPFilter '(gPLink=*)' -SearchBase "CN=Sites,$cfg" -Properties gPLink -Server $pdc -ErrorAction Stop)
    } catch {}
    foreach ($lo in $linkObjs) {
        foreach ($m in [regex]::Matches("$($lo.gPLink)", '\{[0-9A-Fa-f\-]{36}\}')) { [void]$linked.Add($m.Value) }
    }
    $unlinked = @($gpos | Where-Object { -not $linked.Contains("{$($_.Id)}") })
    Add-Result 'Group Policy' 'Unlinked GPOs' $(if ($unlinked.Count) { 'Info' } else { 'OK' }) `
        $(if ($unlinked.Count) { "$($unlinked.Count) GPO(s) not linked anywhere" } else { 'All GPOs are linked' }) `
        -Detail (($unlinked | Sort-Object DisplayName | ForEach-Object { "$($_.DisplayName)  (modified $($_.ModificationTime.ToString('yyyy-MM-dd')))" }) -join "`n")

    # 5. GPOs with all settings disabled
    $disabled = @($gpos | Where-Object { "$($_.GpoStatus)" -eq 'AllSettingsDisabled' })
    if ($disabled.Count) {
        Add-Result 'Group Policy' 'Fully disabled GPOs' Info "$($disabled.Count) GPO(s) have all settings disabled" -Detail (($disabled | ForEach-Object DisplayName) -join "`n")
    }
}

Invoke-Check 'Security' {
    if (-not $Ctx.Domain) { return }

    # Privileged user accounts (recursive members of the groups in $SecurityPrivGroups)
    $privSams = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($g in $SecurityPrivGroups) {
        try {
            Get-ADGroupMember -Identity $g -Recursive -ErrorAction Stop |
                Where-Object { $_.objectClass -eq 'user' -and $_.SamAccountName } |
                ForEach-Object { [void]$privSams.Add($_.SamAccountName) }
        } catch {}
    }

    # Password never expires
    $pne     = @(Get-ADUser -Filter "Enabled -eq 'True' -and PasswordNeverExpires -eq 'True'" -Properties PasswordLastSet -ErrorAction Stop)
    $pnePriv = @($pne | Where-Object { $privSams.Contains($_.SamAccountName) })
    if ($pnePriv.Count) {
        Add-Result 'Security' 'Password never expires' Warning "$($pnePriv.Count) privileged account(s) have non-expiring passwords ($($pne.Count) accounts in total)" `
            -Detail (($pnePriv | ForEach-Object { "{0,-25} password set {1}" -f $_.SamAccountName, $(if ($_.PasswordLastSet) { $_.PasswordLastSet.ToString('yyyy-MM-dd') } else { 'never' }) }) -join "`n")
    } else {
        Add-Result 'Security' 'Password never expires' $(if ($pne.Count) { 'Info' } else { 'OK' }) "$($pne.Count) enabled accounts with non-expiring passwords (none privileged)" `
            -Detail (($pne | Select-Object -First 50 | ForEach-Object SamAccountName) -join ', ')
    }

    # Kerberos pre-auth disabled (AS-REP roastable)
    $asrep = @(Get-ADUser -Filter "Enabled -eq 'True' -and DoesNotRequirePreAuth -eq 'True'" -ErrorAction Stop)
    if ($asrep.Count) {
        $st = $(if (@($asrep | Where-Object { $privSams.Contains($_.SamAccountName) }).Count) { 'Critical' } else { 'Warning' })
        Add-Result 'Security' 'Kerberos pre-auth disabled' $st "$($asrep.Count) account(s) do not require Kerberos pre-authentication (AS-REP roastable)" `
            -Detail (($asrep | ForEach-Object SamAccountName) -join ', ')
    } else {
        Add-Result 'Security' 'Kerberos pre-auth disabled' OK 'No accounts with pre-authentication disabled'
    }

    # Privileged accounts with SPNs (Kerberoastable)
    $spnUsers = @(Get-ADUser -LDAPFilter '(&(servicePrincipalName=*)(!(userAccountControl:1.2.840.113556.1.4.803:=2)))' -Properties servicePrincipalName -ErrorAction Stop)
    $spnPriv  = @($spnUsers | Where-Object { $privSams.Contains($_.SamAccountName) })
    if ($spnPriv.Count) {
        Add-Result 'Security' 'Privileged accounts with SPN' Warning "$($spnPriv.Count) privileged account(s) have SPNs (Kerberoastable) - use gMSAs or remove privileges" `
            -Detail (($spnPriv | ForEach-Object { "$($_.SamAccountName): $(@($_.servicePrincipalName)[0])" }) -join "`n")
    } else {
        Add-Result 'Security' 'Privileged accounts with SPN' OK "No privileged accounts with SPNs ($($spnUsers.Count) user accounts with SPNs in total)"
    }

    # Protected Users coverage
    try {
        $pu    = @(Get-ADGroupMember -Identity 'Protected Users' -Recursive -ErrorAction Stop | ForEach-Object SamAccountName)
        $notPu = @($privSams | Where-Object { $_ -notin $pu } | Sort-Object)
        Add-Result 'Security' 'Protected Users' $(if ($notPu.Count) { 'Info' } else { 'OK' }) `
            "$($privSams.Count - $notPu.Count) of $($privSams.Count) privileged accounts are in Protected Users" `
            -Detail $(if ($notPu.Count) { "Not protected (leave break-glass and service accounts out deliberately): $($notPu -join ', ')" } else { '' })
    } catch {
        Add-Result 'Security' 'Protected Users' Info "Protected Users group not available: $($_.Exception.Message)"
    }

    # Unconstrained delegation (DCs legitimately have it - excluded via primary group 516/521)
    $udComp = @(Get-ADComputer -Filter "TrustedForDelegation -eq 'True' -and PrimaryGroupID -ne 516 -and PrimaryGroupID -ne 521" -ErrorAction Stop)
    $udUser = @(Get-ADUser -Filter "TrustedForDelegation -eq 'True'" -ErrorAction Stop)
    $udAll  = @($udComp | ForEach-Object { "Computer: $($_.Name)" }) + @($udUser | ForEach-Object { "User: $($_.SamAccountName)" })
    if ($udAll.Count) {
        Add-Result 'Security' 'Unconstrained delegation' Warning "$($udAll.Count) non-DC object(s) trusted for unconstrained delegation - move to constrained/RBCD" -Detail ($udAll -join "`n")
    } else {
        Add-Result 'Security' 'Unconstrained delegation' OK 'Only DCs are trusted for unconstrained delegation'
    }

    # LAPS coverage (Windows LAPS and/or legacy Microsoft LAPS)
    $schemaNC  = (Get-ADRootDSE).schemaNamingContext
    $lapsAttrs = @()
    foreach ($a in 'msLAPS-PasswordExpirationTime','ms-Mcs-AdmPwdExpirationTime') {
        if (Get-ADObject -SearchBase $schemaNC -LDAPFilter "(lDAPDisplayName=$a)" -ErrorAction SilentlyContinue) { $lapsAttrs += $a }
    }
    if (-not $lapsAttrs.Count) {
        Add-Result 'Security' 'LAPS coverage' Warning 'LAPS schema attributes not found - local admin passwords are not managed by LAPS'
    } else {
        $comps = @(Get-ADComputer -Filter "Enabled -eq 'True' -and OperatingSystem -like 'Windows*' -and PrimaryGroupID -ne 516 -and PrimaryGroupID -ne 521" `
                    -Properties $lapsAttrs -ErrorAction Stop)
        $missing = @($comps | Where-Object { $c = $_; -not @($lapsAttrs | Where-Object { $c.$_ }).Count })
        $pct = $(if ($comps.Count) { [math]::Round(100 * ($comps.Count - $missing.Count) / $comps.Count, 1) } else { 100 })
        $st  = $(if ($pct -lt $Thresholds.LapsCoverageWarnPct) { 'Warning' } else { 'OK' })
        $csv = Join-Path $ReportRoot "NoLAPS_$TodayTag.csv"
        if ($missing.Count) { $missing | Select-Object Name, DistinguishedName | Export-Csv $csv -NoTypeInformation }
        Add-Result 'Security' 'LAPS coverage' $st "$pct% of $($comps.Count) Windows computers have a LAPS password ($($missing.Count) without; attributes: $($lapsAttrs -join ', '))" `
            -Detail $(if ($missing.Count) { "Full list: $csv`n" + (($missing | Select-Object -First 30 | ForEach-Object Name) -join ', ') } else { '' })
    }
}
#endregion

#region ========================== Report rendering =======================
$RunTime    = (Get-Date) - $StartTime
$DomainName = $(if ($Ctx.Domain) { $Ctx.Domain.DNSRoot } else { $env:USERDNSDOMAIN })
$MaxRank    = ($Results | Measure-Object Rank -Maximum).Maximum
$Overall    = switch ([int]$MaxRank) { 3 { 'Critical' } 2 { 'Error' } 1 { 'Warning' } default { 'OK' } }
$CountCrit  = @($Results | Where-Object Status -eq 'Critical').Count
$CountWarn  = @($Results | Where-Object Status -eq 'Warning').Count
$CountErr   = @($Results | Where-Object Status -eq 'Error').Count
$OverallText = @{ OK = 'All checks passed'; Warning = 'Healthy - warnings to review'; Error = 'Some checks could not run'; Critical = 'Critical issues detected' }
$MatrixCols = @('Connectivity','Services','Replication','DCDiag','DNS','Time','SYSVOL','Certs','Patching','Disk','Events','Uptime')

$Font = 'font-family:Segoe UI,Arial,Helvetica,sans-serif;'
$Mono = 'font-family:Consolas,Courier New,monospace;'

function ConvertTo-HtmlText([string]$s) {
    if ($null -eq $s) { return '' }
    return [Net.WebUtility]::HtmlEncode($s)
}
function ConvertTo-HtmlMultiline([string]$s) { (ConvertTo-HtmlText $s) -replace "`r?`n", '<br>' }

function New-Pill([string]$Status, [string]$Text) {
    $st = $StatusStyle[$Status]; if (-not $Text) { $Text = $st.Label }
    "<span style='display:inline-block;padding:2px 8px;border-radius:10px;background:$($st.Bg);color:$($st.Fg);border:1px solid $($st.Solid);font-weight:600;font-size:11px;white-space:nowrap'>$(ConvertTo-HtmlText $Text)</span>"
}

function New-SectionTitle([string]$Title) {
    "<tr><td style='padding:22px 24px 8px 24px;$Font font-size:16px;font-weight:600;color:#1f2933;border-bottom:2px solid #e3e6ea'>$(ConvertTo-HtmlText $Title)</td></tr>"
}

function Format-ResultTable([object[]]$Rows, [switch]$ShowTarget, [int]$DetailMax = 0) {
    $th = "style='text-align:left;padding:8px;background:#f4f5f7;color:#52606d;font-size:12px;border-bottom:1px solid #dde1e6'"
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;$Font font-size:13px'>")
    [void]$sb.Append("<tr><th $th>Status</th>")
    if ($ShowTarget) { [void]$sb.Append("<th $th>Target</th>") }
    [void]$sb.Append("<th $th>Check</th><th $th>Result</th></tr>")
    foreach ($r in $Rows) {
        $st = $StatusStyle[$r.Status]
        $detail = ''
        if ($DetailMax -ne 0 -and $r.Detail) {
            $d = $r.Detail
            if ($DetailMax -gt 0 -and $d.Length -gt $DetailMax) { $d = $d.Substring(0, $DetailMax) + "`n... (truncated - see attached report)" }
            $detail = "<div style='margin-top:4px;$Mono font-size:11px;color:#616e7c'>$(ConvertTo-HtmlMultiline $d)</div>"
        }
        $td = "style='padding:8px;border-bottom:1px solid #eef0f2;vertical-align:top'"
        [void]$sb.Append("<tr><td style='padding:8px;border-bottom:1px solid #eef0f2;border-left:4px solid $($st.Solid);vertical-align:top;white-space:nowrap'>$(New-Pill $r.Status)</td>")
        if ($ShowTarget) { [void]$sb.Append("<td $td><b>$(ConvertTo-HtmlText (Get-ShortName $r.Target))</b></td>") }
        [void]$sb.Append("<td $td>$(ConvertTo-HtmlText $r.Category)<br><span style='color:#7b8794;font-size:12px'>$(ConvertTo-HtmlText $r.Check)</span></td>")
        [void]$sb.Append("<td $td>$(ConvertTo-HtmlText $r.Message)$detail</td></tr>")
    }
    [void]$sb.Append('</table>')
    $sb.ToString()
}

function Format-DcMatrix {
    $th = "style='padding:6px 4px;background:#f4f5f7;color:#52606d;font-size:11px;border:1px solid #e3e6ea;text-align:center'"
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<table width='100%' cellpadding='0' cellspacing='0' style='border-collapse:collapse;$Font'>")
    [void]$sb.Append("<tr><th $th style='text-align:left'>Domain controller</th>")
    foreach ($c in $MatrixCols) { [void]$sb.Append("<th $th>$c</th>") }
    [void]$sb.Append('</tr>')
    foreach ($dc in $Ctx.DCs) {
        $h = $dc.HostName
        $tags = @($dc.Site)
        if ($h -ieq $Ctx.PDC)     { $tags += 'PDC' }
        if ($dc.IsGlobalCatalog)  { $tags += 'GC' }
        if ($dc.IsReadOnly)       { $tags += 'RODC' }
        [void]$sb.Append("<tr><td style='padding:6px 8px;border:1px solid #e3e6ea;font-size:13px;white-space:nowrap'><b>$(Get-ShortName $h)</b><br><span style='color:#7b8794;font-size:11px'>$((($tags | ForEach-Object { ConvertTo-HtmlText $_ }) -join ' &middot; '))</span></td>")
        foreach ($c in $MatrixCols) {
            $rows = @($Results | Where-Object { $_.Target -eq $h -and $_.Category -eq $c })
            $s  = Get-WorstStatus @($rows | ForEach-Object Status)
            $st = $StatusStyle[$s]
            $tip = ConvertTo-HtmlText (($rows | ForEach-Object { "$($_.Check): $($_.Message)" }) -join ' | ')
            [void]$sb.Append("<td align='center' bgcolor='$($st.Bg)' title='$tip' style='background:$($st.Bg);color:$($st.Fg);font-weight:700;font-size:11px;padding:6px 4px;border:1px solid #e3e6ea'>$($st.Short)</td>")
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</table>')
    $legend = ('OK','Warning','Critical','Error','Info','NA' | ForEach-Object { New-Pill $_ }) -join ' '
    [void]$sb.Append("<div style='margin-top:8px;font-size:11px;color:#7b8794'>$legend &nbsp; (hover a cell in the attached report for details)</div>")
    $sb.ToString()
}

function Build-Report([switch]$Full) {
    $width = $(if ($Full) { 1150 } else { 1040 })
    $os = $StatusStyle[$Overall]
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width'><title>AD Health - $DomainName</title></head>")
    [void]$sb.Append("<body style='margin:0;padding:0;background:#f4f5f7;$Font'>")
    [void]$sb.Append("<table role='presentation' width='100%' cellpadding='0' cellspacing='0' bgcolor='#f4f5f7'><tr><td align='center' style='padding:16px'>")
    [void]$sb.Append("<table role='presentation' width='$width' cellpadding='0' cellspacing='0' style='width:${width}px;max-width:100%;background:#ffffff;border:1px solid #dde1e6'>")

    # Banner
    [void]$sb.Append("<tr><td bgcolor='$($os.Solid)' style='background:$($os.Solid);padding:20px 24px;color:#ffffff;$Font'>")
    [void]$sb.Append("<div style='font-size:12px;letter-spacing:1px;text-transform:uppercase;opacity:.9'>Active Directory daily health check</div>")
    [void]$sb.Append("<div style='font-size:24px;font-weight:700;margin-top:4px'>$($os.Label) &mdash; $($OverallText[$Overall])</div>")
    [void]$sb.Append("<div style='font-size:13px;margin-top:6px'>$(ConvertTo-HtmlText $DomainName) &middot; $(Get-Date -Format 'dddd dd MMMM yyyy HH:mm')</div></td></tr>")

    # Stat tiles
    $tile = {
        param($label, $value, $status)
        $s = $StatusStyle[$status]
        "<td width='25%' align='center' bgcolor='$($s.Bg)' style='background:$($s.Bg);padding:12px;border:4px solid #ffffff'><div style='font-size:26px;font-weight:700;color:$($s.Fg)'>$value</div><div style='font-size:12px;color:$($s.Fg)'>$label</div></td>"
    }
    [void]$sb.Append("<tr><td style='padding:16px 20px 0 20px'><table width='100%' cellpadding='0' cellspacing='0'><tr>")
    $dcStatus = $(if ($Ctx.Reachable.Count -lt $Ctx.DCs.Count) { 'Critical' } else { 'OK' })
    [void]$sb.Append((& $tile 'DCs reachable' "$($Ctx.Reachable.Count)/$($Ctx.DCs.Count)" $dcStatus))
    [void]$sb.Append((& $tile 'Critical' $CountCrit $(if ($CountCrit) { 'Critical' } else { 'OK' })))
    [void]$sb.Append((& $tile 'Warnings' $CountWarn $(if ($CountWarn) { 'Warning' } else { 'OK' })))
    [void]$sb.Append((& $tile 'Checks failed to run' $CountErr $(if ($CountErr) { 'Error' } else { 'OK' })))
    [void]$sb.Append('</tr></table></td></tr>')

    # Issues
    [void]$sb.Append((New-SectionTitle 'Needs attention'))
    $issues = @($Results | Where-Object { $_.Rank -ge 1 } | Sort-Object @{ e = 'Rank'; Descending = $true }, Target, Category)
    [void]$sb.Append("<tr><td style='padding:8px 24px'>")
    if ($issues.Count) {
        [void]$sb.Append((Format-ResultTable $issues -ShowTarget -DetailMax $(if ($Full) { -1 } else { 600 })))
    } else {
        [void]$sb.Append("<div style='padding:14px;background:$($StatusStyle.OK.Bg);color:$($StatusStyle.OK.Fg);border-left:4px solid $($StatusStyle.OK.Solid);font-weight:600'>Nothing needs attention today.</div>")
    }
    [void]$sb.Append('</td></tr>')

    # DC matrix
    if ($Ctx.DCs.Count) {
        [void]$sb.Append((New-SectionTitle 'Domain controller status'))
        [void]$sb.Append("<tr><td style='padding:8px 24px'>$(Format-DcMatrix)</td></tr>")
    }

    # Domain-wide
    $domainRows = @($Results | Where-Object { $_.Target -eq 'Domain' } | Sort-Object Category, Check)
    if ($domainRows.Count) {
        [void]$sb.Append((New-SectionTitle 'Domain-wide checks'))
        [void]$sb.Append("<tr><td style='padding:8px 24px'>$(Format-ResultTable $domainRows -DetailMax $(if ($Full) { -1 } else { 0 }))</td></tr>")
    }

    if ($Full) {
        foreach ($dc in $Ctx.DCs) {
            $rows = @($Results | Where-Object { $_.Target -eq $dc.HostName } | Sort-Object Category, Check)
            if (-not $rows.Count) { continue }
            [void]$sb.Append((New-SectionTitle "$(Get-ShortName $dc.HostName) - all results"))
            [void]$sb.Append("<tr><td style='padding:8px 24px'>$(Format-ResultTable $rows -DetailMax -1)</td></tr>")
        }
        if ($RawSections.Count) {
            [void]$sb.Append((New-SectionTitle 'Appendix - raw command output'))
            foreach ($s in $RawSections) {
                [void]$sb.Append("<tr><td style='padding:8px 24px'><div style='font-weight:600;font-size:13px;margin:8px 0 4px'>$(ConvertTo-HtmlText $s.Title)</div>")
                [void]$sb.Append("<pre style='$Mono font-size:11px;background:#f8f9fa;border:1px solid #e3e6ea;padding:10px;white-space:pre-wrap;margin:0'>$(ConvertTo-HtmlText $s.Text)</pre></td></tr>")
            }
        }
    }

    # Footer
    $foot = "Generated on $env:COMPUTERNAME by Daily-ADHealthCheck.ps1 v$ScriptVersion in $([math]::Round($RunTime.TotalMinutes,1)) min. "
    $foot += $(if ($Full) { "Results CSV: $CsvFile" } else { 'Full report with per-DC results and raw command output is attached.' })
    [void]$sb.Append("<tr><td style='padding:18px 24px;font-size:11px;color:#7b8794;border-top:1px solid #e3e6ea'>$(ConvertTo-HtmlText $foot)</td></tr>")
    [void]$sb.Append('</table></td></tr></table></body></html>')
    $sb.ToString()
}

$FullHtml  = Build-Report -Full
$EmailHtml = Build-Report
$FullHtml | Out-File -FilePath $HtmlFile -Encoding UTF8
$Results | Select-Object Status, Target, Category, Check, Message, Detail | Export-Csv $CsvFile -NoTypeInformation -Encoding UTF8
Write-Host "Report saved: $HtmlFile  (overall: $Overall, critical $CountCrit, warnings $CountWarn, check errors $CountErr)"
#endregion

#region ========================== Email ==================================
$ExitCode = switch ($Overall) { 'OK' { 0 } 'Warning' { 1 } default { 2 } }

$sendMail = -not $NoEmail
if ($sendMail -and $EmailOnlyOnIssues -and $Overall -eq 'OK') {
    Write-Host 'Healthy and -EmailOnlyOnIssues set - email not sent.'
    $sendMail = $false
}
if ($sendMail) {
    $tag = @{ OK = '[OK]'; Warning = '[WARNING]'; Error = '[CHECK ERRORS]'; Critical = '[CRITICAL]' }[$Overall]
    $mail = @{
        SmtpServer  = $SmtpServer
        Port        = $SmtpPort
        From        = $MailFrom
        To          = $MailTo
        Subject     = "$tag AD Health - $DomainName - $(Get-Date -Format 'yyyy-MM-dd') (Crit: $CountCrit, Warn: $CountWarn)"
        Body        = $EmailHtml
        BodyAsHtml  = $true
        Encoding    = [Text.Encoding]::UTF8
        Attachments = $HtmlFile
        Priority    = $(if ($Overall -eq 'Critical') { 'High' } else { 'Normal' })
    }
    if ($UseSsl)         { $mail.UseSsl     = $true }
    if ($SmtpCredential) { $mail.Credential = $SmtpCredential }
    try {
        Send-MailMessage @mail -ErrorAction Stop -WarningAction SilentlyContinue
        Write-Host "Email sent to $($MailTo -join ', ')"
    } catch {
        Write-Error "Failed to send email via ${SmtpServer}: $($_.Exception.Message)"
        $ExitCode = 3
    }
}
#endregion

#region ========================== Housekeeping ===========================
try {
    Get-ChildItem -Path $ReportRoot -File -ErrorAction Stop |
        Where-Object { $_.Name -match '^(ADHealth|InactiveUsers|StaleComputers|NoLAPS)_\d{8}' -and $_.LastWriteTime -lt (Get-Date).AddDays(-$RetentionDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
} catch {}
if ($TranscriptOn) { try { Stop-Transcript | Out-Null } catch {} }
exit $ExitCode
#endregion
