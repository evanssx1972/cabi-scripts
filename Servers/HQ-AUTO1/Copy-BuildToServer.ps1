<#
.SYNOPSIS
    Copies the HQ-AUTO1 build scripts from this PC to the server over PowerShell remoting.

.DESCRIPTION
    Run on your own PC (where C:\Scripts lives). Finds where the build scripts already are on the
    server (or uses -Destination), creates the folder if needed, copies the latest *.ps1 and
    README.md from this folder, unblocks them and lists what is there.

.EXAMPLE
    .\Copy-BuildToServer.ps1
.EXAMPLE
    .\Copy-BuildToServer.ps1 -Credential (Get-Credential CABI_UK\sp_sevans) -Destination D:\Build
#>
[CmdletBinding()]
param(
    [string]$ComputerName = 'HQ-AUTO1',
    [string]$Destination,                       # blank = auto-detect existing copy, else D:\Build
    [pscredential]$Credential
)
$ErrorActionPreference = 'Stop'
$source = $PSScriptRoot

$sp = @{ ComputerName = $ComputerName }
if ($Credential) { $sp.Credential = $Credential }
$s = New-PSSession @sp
try {
    if (-not $Destination) {
        $found = Invoke-Command -Session $s {
            Get-ChildItem C:\, D:\ -Filter '03-Install-AutomationPrereqs.ps1' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -notlike '*\agent\_work\*' } | Select-Object -First 1 -ExpandProperty DirectoryName
        }
        $Destination = $(if ($found) { $found } else { 'D:\Build' })
        Write-Host "Destination on ${ComputerName}: $Destination" -ForegroundColor Cyan
    }
    Invoke-Command -Session $s { New-Item -ItemType Directory -Path $using:Destination -Force | Out-Null }
    $files = Get-ChildItem -Path $source -File | Where-Object { $_.Extension -in '.ps1', '.md' }
    foreach ($f in $files) { Copy-Item -Path $f.FullName -Destination $Destination -ToSession $s -Force }
    Invoke-Command -Session $s {
        Get-ChildItem "$using:Destination\*.ps1" | Unblock-File
        Get-ChildItem $using:Destination | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
    }
    Write-Host "Copied $($files.Count) files to ${ComputerName}:$Destination" -ForegroundColor Green
}
finally { Remove-PSSession $s }
