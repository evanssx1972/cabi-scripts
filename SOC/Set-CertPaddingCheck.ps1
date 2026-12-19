<#
.SYNOPSIS
  CVE-2013-3900 (WinVerifyTrust signature padding) - report or set EnableCertPaddingCheck on Windows servers. Nessus plugin
  "WinVerifyTrust Signature Validation CVE-2013-3900 Mitigation (EnableCertPaddingCheck)", on the CISA KEV list.
.DESCRIPTION
  Default = REPORT ONLY (changes nothing). -Apply sets, on each server:
     HKLM:\Software\Microsoft\Cryptography\Wintrust\Config               EnableCertPaddingCheck = "1"  (REG_SZ)
     HKLM:\Software\Wow6432Node\Microsoft\Cryptography\Wintrust\Config   EnableCertPaddingCheck = "1"  (REG_SZ)
  saving what was there before to C:\ProgramData\CABI\certpadding-before.json on that server.
  -Rollback puts back exactly what was there before (removes the value if there was none).
  No service restart. Microsoft advise a restart for it to take full effect - it is picked up at the next normal patch reboot;
  Nessus checks the registry, so the finding clears on the next scan. Small risk: a badly-signed old installer may then show
  as unsigned - nothing already installed stops working.
.EXAMPLE
  .\Set-CertPaddingCheck.ps1 -ComputerName HQ-APP1,HQ-APP2                 # report
  .\Set-CertPaddingCheck.ps1 -ComputerName (Get-Content .\vlan4-certpadding.txt) -Apply
  .\Set-CertPaddingCheck.ps1 -ComputerName HQ-APP1 -Rollback
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string[]]$ComputerName, [switch]$Apply, [switch]$Rollback)
$block = {
    param($Apply, $Rollback)
    $paths = 'HKLM:\Software\Microsoft\Cryptography\Wintrust\Config', 'HKLM:\Software\Wow6432Node\Microsoft\Cryptography\Wintrust\Config'
    $bk = 'C:\ProgramData\CABI\certpadding-before.json'
    $now = foreach ($p in $paths) { $v = (Get-ItemProperty -Path $p -Name EnableCertPaddingCheck -ErrorAction SilentlyContinue).EnableCertPaddingCheck
        [pscustomobject]@{ Path = $p; Value = $v } }
    $action = 'report'
    if ($Rollback) {
        if (-not (Test-Path $bk)) { $action = 'no backup - nothing done' }
        else {
            foreach ($b in (Get-Content $bk -Raw | ConvertFrom-Json)) {
                if ($null -eq $b.Value) { Remove-ItemProperty -Path $b.Path -Name EnableCertPaddingCheck -ErrorAction SilentlyContinue }
                else { New-Item -Path $b.Path -Force | Out-Null; New-ItemProperty -Path $b.Path -Name EnableCertPaddingCheck -Value $b.Value -PropertyType String -Force | Out-Null }
            }; $action = 'rolled back'
        }
    } elseif ($Apply) {
        if (($now | Where-Object { $_.Value -ne '1' }).Count -eq 0) { $action = 'already set' }
        else {
            New-Item -ItemType Directory -Path (Split-Path $bk) -Force | Out-Null
            if (-not (Test-Path $bk)) { $now | ConvertTo-Json | Set-Content $bk }      # keep the FIRST backup
            foreach ($p in $paths) { New-Item -Path $p -Force | Out-Null; New-ItemProperty -Path $p -Name EnableCertPaddingCheck -Value '1' -PropertyType String -Force | Out-Null }
            $action = 'set'
        }
    }
    $after = foreach ($p in $paths) { (Get-ItemProperty -Path $p -Name EnableCertPaddingCheck -ErrorAction SilentlyContinue).EnableCertPaddingCheck }
    [pscustomobject]@{ Server = $env:COMPUTERNAME; Before64 = $now[0].Value; Before32 = $now[1].Value; Action = $action
                       After64 = $after[0]; After32 = $after[1]; Compliant = ($after[0] -eq '1' -and $after[1] -eq '1') }
}
$res = foreach ($c in $ComputerName) {
    try { Invoke-Command -ComputerName $c -ScriptBlock $block -ArgumentList $Apply.IsPresent, $Rollback.IsPresent -ErrorAction Stop }
    catch { [pscustomobject]@{ Server = $c; Action = "ERROR: $($_.Exception.Message.Split([Environment]::NewLine)[0])"; Compliant = $false } }
}
$res | Select-Object Server, Before64, Before32, Action, After64, After32, Compliant | Format-Table -AutoSize
"{0} of {1} compliant. Mode: {2}" -f ($res | Where-Object Compliant).Count, $res.Count, $(if ($Apply) { 'APPLY' } elseif ($Rollback) { 'ROLLBACK' } else { 'REPORT ONLY - nothing changed' })
