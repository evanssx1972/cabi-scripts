<#
.SYNOPSIS
    Removes specific expired certificates from CABI domain controllers
    (Zabbix trigger: DCCertificateExpiryCritical).

.DESCRIPTION
    - DRY RUN by default: lists what would be removed. Add -Execute to delete.
    - Only removes a certificate if its CN matches the target list AND it has already expired.
    - Searches every LocalMachine store on each DC.
    - Exports a .cer backup of each certificate to C:\CertBackup on the DC before deleting it.
    - Skips any certificate still bound to an HTTP.sys SSL binding (netsh http show sslcert),
      unless -Force is used.

.EXAMPLE
    .\Remove-ExpiredDCCerts.ps1                      # dry run, all DCs
    .\Remove-ExpiredDCCerts.ps1 -Execute             # remove from all DCs
    .\Remove-ExpiredDCCerts.ps1 -ComputerName hq-dc002 -Execute
#>
[CmdletBinding()]
param(
    [switch]$Execute,
    [switch]$Force,
    [string[]]$ComputerName
)

# DC -> CNs of the expired certificates flagged by Zabbix
$Targets = @{
    'gh-dc1'    = @('72fd470f-c5fe-46e7-87b0-ae7e7c05317d', 'myq.local')
    'hq-dc002'  = @('112ef09d-637c-464a-9bf1-c2168347d557', 'Netwrix Integration API')
    'my-dc2'    = @('daf19857-f034-4f83-971f-4e79b0d114e3')
    'pk-dc002'  = @('0614a654-0310-4dbb-a8a0-57e1fa48b101', 'PK-DC2.cabi.org')
}

if ($ComputerName) {
    $Targets = $Targets.GetEnumerator() | Where-Object { $ComputerName -contains $_.Key } |
        ForEach-Object -Begin { $h = @{} } -Process { $h[$_.Key] = $_.Value } -End { $h }
}

$ScriptBlock = {
    param([string[]]$CNs, [bool]$Execute, [bool]$Force)

    $now       = Get-Date
    $backupDir = 'C:\CertBackup'

    # Thumbprints currently used by HTTP.sys SSL bindings
    $bound = @(netsh http show sslcert 2>$null |
        Select-String 'Certificate Hash\s*:\s*([0-9a-fA-F]+)' |
        ForEach-Object { $_.Matches[0].Groups[1].Value.ToUpper() })

    $certs = Get-ChildItem Cert:\LocalMachine -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_ -is [System.Security.Cryptography.X509Certificates.X509Certificate2] }

    foreach ($cn in $CNs) {
        $pattern = '(^|,\s*)CN=' + [regex]::Escape($cn) + '(\s*,|$)'
        $hits = $certs | Where-Object { $_.Subject -match $pattern -and $_.NotAfter -lt $now }

        if (-not $hits) {
            [pscustomobject]@{ Computer=$env:COMPUTERNAME; Store=''; Subject="CN=$cn"; Thumbprint=''; NotAfter=$null; Action='Not found / not expired' }
            continue
        }

        foreach ($c in $hits) {
            $store  = Split-Path $c.PSParentPath -Leaf
            $action = 'Would remove'

            if ($bound -contains $c.Thumbprint.ToUpper() -and -not $Force) {
                $action = 'SKIPPED - in use by SSL binding (use -Force)'
            }
            elseif ($Execute) {
                try {
                    if (-not (Test-Path $backupDir)) { New-Item $backupDir -ItemType Directory | Out-Null }
                    Export-Certificate -Cert $c -FilePath (Join-Path $backupDir "$($c.Thumbprint).cer") -Force | Out-Null

                    if ($c.HasPrivateKey) { Remove-Item -Path $c.PSPath -DeleteKey -ErrorAction Stop }
                    else                  { Remove-Item -Path $c.PSPath -ErrorAction Stop }
                    $action = 'Removed (backup in C:\CertBackup)'
                }
                catch { $action = "FAILED: $($_.Exception.Message)" }
            }

            [pscustomobject]@{
                Computer   = $env:COMPUTERNAME
                Store      = $store
                Subject    = $c.Subject
                Thumbprint = $c.Thumbprint
                NotAfter   = $c.NotAfter
                Action     = $action
            }
        }
    }
}

if (-not $Execute) { Write-Host "DRY RUN - nothing will be deleted. Re-run with -Execute to remove." -ForegroundColor Yellow }

$results = foreach ($dc in $Targets.Keys) {
    try {
        Invoke-Command -ComputerName $dc -ScriptBlock $ScriptBlock -ArgumentList (,$Targets[$dc]), $Execute.IsPresent, $Force.IsPresent -ErrorAction Stop
    }
    catch {
        [pscustomobject]@{ Computer=$dc; Store=''; Subject=''; Thumbprint=''; NotAfter=$null; Action="UNREACHABLE: $($_.Exception.Message)" }
    }
}

$results | Select-Object Computer, Store, Subject, Thumbprint, NotAfter, Action |
    Sort-Object Computer | Format-Table -AutoSize -Wrap

$log = Join-Path $PWD ("DCCertCleanup_{0:yyyyMMdd_HHmm}.csv" -f (Get-Date))
$results | Select-Object Computer, Store, Subject, Thumbprint, NotAfter, Action | Export-Csv $log -NoTypeInformation
Write-Host "Log written to $log"