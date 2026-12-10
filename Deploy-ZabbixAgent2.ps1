<#
.SYNOPSIS
    Deploys Zabbix Agent 2 to Windows servers and opens TCP 10050 to the Zabbix server only.

.DESCRIPTION
    Targets come either from -ComputerName or from Zabbix itself (-FromZabbix): every host
    linked to the "Windows by Zabbix agent" template whose agent interface isn't yet Available.
    Re-running with -Limit therefore works through the estate in batches.

    Per server (over WinRM):
      * skips it if the old "Zabbix Agent" (v1) service exists (both use port 10050)
      * copies the MSI, installs silently with SERVER/SERVERACTIVE/HOSTNAME, SKIP=fw
      * creates an inbound rule: TCP 10050 from the Zabbix server only
      * checks the service is running and listening
    Afterwards (with an API token) waits, then reads the agent interface availability from Zabbix.
    Results go to a CSV log.

.EXAMPLE
    # See what would be targeted, and test WinRM to each
    .\Deploy-ZabbixAgent2.ps1 -MsiPath .\zabbix_agent2-7.4.x-windows-amd64-openssl.msi `
        -FromZabbix -ZabbixUrl http://10.10.5.54/zabbix/api_jsonrpc.php -ApiToken $t -DryRun

.EXAMPLE
    # Pilot one server
    .\Deploy-ZabbixAgent2.ps1 -MsiPath .\zabbix_agent2.msi -ComputerName HQ-APP01 `
        -ZabbixUrl http://10.10.5.54/zabbix/api_jsonrpc.php -ApiToken $t

.EXAMPLE
    # Next batch of 10 not-yet-available hosts
    .\Deploy-ZabbixAgent2.ps1 -MsiPath .\zabbix_agent2.msi -FromZabbix -ZabbixUrl ... -ApiToken $t -Limit 10
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$MsiPath,
    [string[]]$ComputerName,
    [switch]$FromZabbix,
    [string]$ZabbixUrl,
    [string]$ApiToken,
    [string]$TemplateName = 'Windows by Zabbix agent',
    [string]$ZabbixServer = '10.10.5.54',
    [int]$Limit = 0,
    [string[]]$Exclude = @(),
    [switch]$IncludeIOmart,          # 172.20.x.x hosts are skipped unless set
    [switch]$Force,                  # include hosts already showing Available in Zabbix
    [switch]$DryRun,
    [pscredential]$Credential,
    [int]$VerifyDelaySeconds = 90,
    [string]$LogPath = (Join-Path $PWD "AgentDeploy-$(Get-Date -Format yyyyMMdd-HHmm).csv")
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $MsiPath)) { throw "MSI not found: $MsiPath" }
$MsiPath = (Resolve-Path $MsiPath).Path
if (-not $FromZabbix -and -not $ComputerName) { throw 'Give -ComputerName or -FromZabbix.' }
if ($FromZabbix -and (-not $ZabbixUrl -or -not $ApiToken)) { throw '-FromZabbix needs -ZabbixUrl and -ApiToken.' }

function Invoke-ZbxApi {
    param([string]$Method, $Params)
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 } | ConvertTo-Json -Depth 10
    $r = Invoke-RestMethod -Uri $ZabbixUrl -Method Post -ContentType 'application/json-rpc' `
            -Headers @{ Authorization = "Bearer $ApiToken" } -Body $body
    if ($r.error) { throw "Zabbix API $Method failed: $($r.error.message) $($r.error.data)" }
    $r.result
}

$availText = @{ '0' = 'Unknown'; '1' = 'Available'; '2' = 'Unavailable' }

# ---------- Build target list ----------
$targets = @()
if ($FromZabbix) {
    $tpl = Invoke-ZbxApi 'template.get' @{ output = @('templateid'); filter = @{ host = @($TemplateName) } }
    if (-not $tpl) { throw "Template '$TemplateName' not found." }
    $hosts = Invoke-ZbxApi 'host.get' @{
        output = @('hostid', 'host', 'name', 'status')
        templateids = @($tpl[0].templateid)
        selectInterfaces = @('type', 'ip', 'dns', 'useip', 'main', 'available')
    }
    foreach ($h in $hosts) {
        $if = $h.interfaces | Where-Object { $_.type -eq '1' -and $_.main -eq '1' } | Select-Object -First 1
        if (-not $if) { continue }
        # WinRM/Kerberos wants a name: DNS if set, else the technical host name
        $connect = if ($if.dns) { $if.dns } else { $h.host }
        $targets += [pscustomobject]@{
            HostId = $h.hostid; ZbxHost = $h.host; Connect = $connect; IP = $if.ip
            Before = $availText["$($if.available)"]
        }
    }
} else {
    foreach ($c in $ComputerName) {
        $t = [pscustomobject]@{ HostId = $null; ZbxHost = $c; Connect = $c; IP = $null; Before = 'n/a' }
        if ($ZabbixUrl -and $ApiToken) {
            $h = Invoke-ZbxApi 'host.get' @{ output = @('hostid', 'host'); search = @{ host = $c }
                                           selectInterfaces = @('type', 'ip', 'available') }
            if ($h.Count -eq 1) {
                $if = $h[0].interfaces | Where-Object type -eq '1' | Select-Object -First 1
                $t.HostId = $h[0].hostid; $t.ZbxHost = $h[0].host; $t.IP = $if.ip
                $t.Before = $availText["$($if.available)"]
            } else { Write-Warning "$c : $($h.Count) Zabbix matches; HOSTNAME will be '$c', no API verification." }
        }
        $targets += $t
    }
}

$skipped = @()
$targets = $targets | Where-Object {
    if ($Exclude -contains $_.ZbxHost -or $Exclude -contains $_.Connect) { $skipped += "$($_.ZbxHost) (excluded)"; return $false }
    if (-not $IncludeIOmart -and $_.IP -like '172.20.*') { $skipped += "$($_.ZbxHost) (iOmart 172.20.x - use -IncludeIOmart)"; return $false }
    if ($FromZabbix -and -not $Force -and $_.Before -eq 'Available') { return $false }
    $true
} | Sort-Object ZbxHost
if ($Limit -gt 0) { $targets = $targets | Select-Object -First $Limit }

Write-Host "Targets: $(@($targets).Count)" -ForegroundColor Cyan
$skipped | ForEach-Object { Write-Host "  skip: $_" -ForegroundColor DarkGray }

# ---------- Remote install block ----------
$remoteInstall = {
    param($MsiLocal, $Server, $HostName)
    $r = [ordered]@{ Result = ''; ExitCode = $null; Running = $false; Listening = $false; Message = '' }

    if (Get-Service 'Zabbix Agent' -ErrorAction SilentlyContinue) {
        $r.Result = 'Skipped'; $r.Message = 'Zabbix Agent v1 present (port 10050 clash) - remove it first'
        return [pscustomobject]$r
    }
    if (-not (Get-Service 'Zabbix Agent 2' -ErrorAction SilentlyContinue)) {
        $log = 'C:\Windows\Temp\zabbix_agent2_install.log'
        $msiArgs = @('/i', "`"$MsiLocal`"", '/qn', '/norestart', '/l*v', "`"$log`"",
                     "SERVER=$Server", "SERVERACTIVE=$Server", "HOSTNAME=`"$HostName`"",
                     'SKIP=fw', 'ENABLEPATH=1')
        $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
        $r.ExitCode = $p.ExitCode
        if ($p.ExitCode -notin 0, 3010) {
            $r.Result = 'Failed'; $r.Message = "msiexec exit $($p.ExitCode), see $log"
            return [pscustomobject]$r
        }
        $r.Message = 'Installed'
    } else { $r.Message = 'Agent 2 already installed (config not changed)' }

    $ruleName = 'Zabbix Agent 2 - TCP 10050 from Zabbix server'
    if (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) {
        Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort 10050 `
            -RemoteAddress $Server -Action Allow -Profile Any | Out-Null
    } else {
        netsh advfirewall firewall delete rule name="$ruleName" | Out-Null
        netsh advfirewall firewall add rule name="$ruleName" dir=in action=allow protocol=TCP localport=10050 remoteip=$Server | Out-Null
    }

    Set-Service 'Zabbix Agent 2' -StartupType Automatic
    Start-Service 'Zabbix Agent 2' -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    $r.Running = (Get-Service 'Zabbix Agent 2').Status -eq 'Running'
    $r.Listening = [bool](netstat -ano | Select-String -Pattern ':10050\s+\S+\s+LISTENING')
    $r.Result = if ($r.Running -and $r.Listening) { 'OK' } else { 'Check' }
    [pscustomobject]$r
}

# ---------- Run ----------
$results = @()
foreach ($t in $targets) {
    $row = [ordered]@{
        ZbxHost = $t.ZbxHost; Connect = $t.Connect; IP = $t.IP; Before = $t.Before
        Result = ''; ExitCode = $null; Running = $null; Listening = $null; ZabbixAfter = ''; Message = ''
    }
    $sessArgs = @{ ComputerName = $t.Connect }
    if ($Credential) { $sessArgs.Credential = $Credential }

    if ($DryRun) {
        try { Test-WSMan @sessArgs -ErrorAction Stop | Out-Null; $row.Result = 'DryRun'; $row.Message = 'WinRM OK' }
        catch { $row.Result = 'DryRun'; $row.Message = "WinRM FAILED: $($_.Exception.Message.Split("`n")[0])" }
        Write-Host ("{0,-30} {1,-40} {2}" -f $t.ZbxHost, $t.Connect, $row.Message)
        $results += [pscustomobject]$row; continue
    }

    Write-Host "==> $($t.ZbxHost) ($($t.Connect))" -ForegroundColor Cyan
    $s = $null
    try {
        $s = New-PSSession @sessArgs
        $remoteMsi = 'C:\Windows\Temp\zabbix_agent2.msi'
        Copy-Item -Path $MsiPath -Destination $remoteMsi -ToSession $s -Force
        $out = Invoke-Command -Session $s -ScriptBlock $remoteInstall -ArgumentList $remoteMsi, $ZabbixServer, $t.ZbxHost
        Invoke-Command -Session $s -ScriptBlock { Remove-Item 'C:\Windows\Temp\zabbix_agent2.msi' -Force -ErrorAction SilentlyContinue }
        foreach ($k in 'Result', 'ExitCode', 'Running', 'Listening', 'Message') { $row[$k] = $out.$k }
    } catch {
        $row.Result = 'Failed'; $row.Message = $_.Exception.Message.Split("`n")[0]
    } finally { if ($s) { Remove-PSSession $s } }

    $colour = @{ OK = 'Green'; Check = 'Yellow'; Skipped = 'Yellow'; Failed = 'Red' }[$row.Result]
    Write-Host "    $($row.Result): $($row.Message)" -ForegroundColor $colour
    $row.HostId = $t.HostId
    $results += [pscustomobject]$row
}

# ---------- Verify from Zabbix ----------
$toVerify = $results | Where-Object { $_.Result -in 'OK', 'Check' -and $_.HostId }
if (-not $DryRun -and $ApiToken -and $toVerify) {
    Write-Host "Waiting $VerifyDelaySeconds s for Zabbix to poll..." -ForegroundColor Cyan
    Start-Sleep -Seconds $VerifyDelaySeconds
    $after = Invoke-ZbxApi 'host.get' @{ output = @('hostid'); hostids = @($toVerify.HostId)
                                         selectInterfaces = @('type', 'available', 'error') }
    foreach ($a in $after) {
        $if = $a.interfaces | Where-Object type -eq '1' | Select-Object -First 1
        $r = $results | Where-Object HostId -eq $a.hostid
        $r.ZabbixAfter = $availText["$($if.available)"]
        if ($if.error) { $r.Message = "$($r.Message); Zabbix: $($if.error)" }
    }
}

$results | Select-Object ZbxHost, Connect, IP, Before, Result, ExitCode, Running, Listening, ZabbixAfter, Message |
    Export-Csv -Path $LogPath -NoTypeInformation
$results | Format-Table ZbxHost, Result, Running, Listening, ZabbixAfter, Message -AutoSize
Write-Host "Log: $LogPath" -ForegroundColor Cyan
