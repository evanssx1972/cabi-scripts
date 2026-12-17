<#
  Clears WindowsDiskFreeLow on C: - shows what is using the space and frees only safe things.
    .\Clear-WindowsDiskSpace.ps1 -ComputerName hq-biolomics01           READ-ONLY report
    .\Clear-WindowsDiskSpace.ps1 -ComputerName hq-biolomics01 -Apply    delete: Windows\Temp + user temp files > 7 days, Windows Update download cache,
                                                                         CBS/DISM logs > 30 days, recycle bin, IIS logs > 30 days (if IIS is installed)
  Optional -ComponentCleanup also runs DISM /StartComponentCleanup (WinSxS) - can take 10-30 minutes, no reboot needed.
  Impact: none on running applications. Nothing in program folders, user profiles' documents or application data is touched.
#>
param([Parameter(Mandatory)][string]$ComputerName, [switch]$Apply, [switch]$ComponentCleanup)
Invoke-Command -ComputerName $ComputerName -ArgumentList $Apply.IsPresent, $ComponentCleanup.IsPresent {
    param($Apply, $Dism)
    function Free { $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"; '{0:N1} GB free of {1:N0} GB ({2:N1}%)' -f ($d.FreeSpace/1GB), ($d.Size/1GB), ($d.FreeSpace*100/$d.Size) }
    function Size($p, $days = 0) { if (-not (Test-Path $p)) { return 0 }
        $c = (Get-Date).AddDays(-$days); [math]::Round(((Get-ChildItem $p -Recurse -File -Force -ErrorAction SilentlyContinue | ? { $days -eq 0 -or $_.LastWriteTime -lt $c } | Measure-Object Length -Sum).Sum)/1GB, 2) }
    "== $env:COMPUTERNAME C: $(Free)"
    "== biggest top-level folders on C: (GB)"
    Get-ChildItem C:\ -Directory -Force -ErrorAction SilentlyContinue | % { [pscustomobject]@{ Folder = $_.FullName; GB = Size $_.FullName } } | Sort GB -Desc | Select -First 10 | ft -AutoSize | Out-String
    $items = @(
        @{ N = 'Windows\Temp (>7 days)';             P = "$env:windir\Temp";                          D = 7 },
        @{ N = 'Windows Update download cache';      P = "$env:windir\SoftwareDistribution\Download"; D = 0 },
        @{ N = 'CBS / DISM logs (>30 days)';         P = "$env:windir\Logs\CBS";                      D = 30 },
        @{ N = 'IIS logs (>30 days)';                P = 'C:\inetpub\logs\LogFiles';                  D = 30 })
    $items += Get-ChildItem C:\Users -Directory -ErrorAction SilentlyContinue | % { @{ N = "Temp of $($_.Name) (>7 days)"; P = "$($_.FullName)\AppData\Local\Temp"; D = 7 } }
    "== what -Apply would free (GB)"
    $items | % { [pscustomobject]@{ Item = $_.N; GB = Size $_.P $_.D } } | ? GB -gt 0 | Sort GB -Desc | ft -AutoSize | Out-String
    if (-not $Apply) { "Read-only. Run with -Apply to delete the items above (add -ComponentCleanup for WinSxS). If the big folder is application data, it needs the application owner instead."; return }
    foreach ($i in $items) { if (Test-Path $i.P) { $c = (Get-Date).AddDays(-$i.D)
        Get-ChildItem $i.P -Recurse -File -Force -ErrorAction SilentlyContinue | ? { $i.D -eq 0 -or $_.LastWriteTime -lt $c } | Remove-Item -Force -ErrorAction SilentlyContinue } }
    Clear-RecycleBin -DriveLetter C -Force -ErrorAction SilentlyContinue
    if ($Dism) { "Running DISM component cleanup (can take 10-30 minutes)..."; Dism.exe /Online /Cleanup-Image /StartComponentCleanup /Quiet }
    "== after: C: $(Free)"
}
