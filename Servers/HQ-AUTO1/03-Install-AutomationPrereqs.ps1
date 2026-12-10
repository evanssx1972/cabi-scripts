<#
.SYNOPSIS
    Installs the tools and baseline hardening for the automation server HQ-AUTO1.

.DESCRIPTION
    Safe to re-run: every step checks first and skips what is already done. Each step is
    reported OK / SKIPPED / FAILED in a summary at the end, and a full log is kept.

      1  Folders        C:\Tools (on machine PATH), D:\Scripts, D:\ScriptOutput, D:\agent -
                        inheritance removed so only Administrators/SYSTEM can write
      2  RSAT           AD DS tools (repadmin, dcdiag), AD PowerShell, DNS, GPMC, DFS management
      3  PowerShell 7   Latest stable (MSI, updated via Microsoft Update), alongside 5.1
      4  Git            Git for Windows (includes Git Credential Manager)
      5  Azure CLI      + azure-devops extension
      6  Kubernetes     kubectl + kubelogin (via az aks install-cli) and helm
      7  PS modules     Az, Microsoft.Graph(+Beta), ExchangeOnlineManagement, PnP.PowerShell (PS7),
                        ImportExcel, PSScriptAnalyzer, SecretManagement/SecretStore
      8  Hardening      PowerShell script-block logging, larger event logs, SMB1 removed,
                        Print Spooler disabled, firewall on, execution policy RemoteSigned,
                        long paths enabled
      9  Verify         Prints versions of everything installed

    Not automated (needs installer media / licence): Veeam Backup & Replication Console,
    which provides the Veeam PowerShell module used by HQ_Veeam_JobBuilder.ps1.

.EXAMPLE
    .\03-Install-AutomationPrereqs.ps1
.EXAMPLE
    .\03-Install-AutomationPrereqs.ps1 -SkipModules     # tools only, modules later

.NOTES
    Step 3 of the HQ-AUTO1 build. Run on HQ-AUTO1 in an elevated Windows PowerShell 5.1 window.
    The module step downloads several GB and can take 20-40 minutes.
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$ToolsDir   = 'C:\Tools',
    [string]$OutputDir  = 'D:\ScriptOutput',
    [string]$ScriptsDir = 'D:\Scripts',
    [string]$AgentDir   = 'D:\agent',
    [switch]$SkipModules,
    [switch]$SkipHardening
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$BuildLogDir = Join-Path $OutputDir 'Build'
New-Item -ItemType Directory -Path $BuildLogDir -Force | Out-Null
$LogFile = Join-Path $BuildLogDir "03-Install-AutomationPrereqs_$(Get-Date -Format yyyyMMdd-HHmm).log"
Start-Transcript -Path $LogFile | Out-Null

$Temp    = Join-Path $env:TEMP 'hq-auto1-build'
New-Item -ItemType Directory -Path $Temp -Force | Out-Null
$Summary = New-Object System.Collections.Generic.List[object]
$script:RestartNeeded = $false
$AzCmd = "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin\az.cmd"
$Pwsh  = "$env:ProgramFiles\PowerShell\7\pwsh.exe"
$Git   = "$env:ProgramFiles\Git\cmd\git.exe"

function Invoke-Step([string]$Name, [scriptblock]$Body) {
    Write-Host "`n>> $Name" -ForegroundColor Cyan
    try {
        $note = & $Body
        $result = $(if ("$note" -like 'SKIP*') { 'SKIPPED' } else { 'OK' })
        $Summary.Add([pscustomobject]@{ Step = $Name; Result = $result; Note = "$note" })
    } catch {
        Write-Warning "$Name failed: $($_.Exception.Message)"
        $Summary.Add([pscustomobject]@{ Step = $Name; Result = 'FAILED'; Note = $_.Exception.Message })
    }
}
function Save-Download([string]$Url, [string]$FileName) {
    $path = Join-Path $Temp $FileName
    Write-Host "   downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $path -UseBasicParsing
    $path
}
function Add-MachinePath([string]$Dir) {
    $p = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    if (($p -split ';') -notcontains $Dir) {
        [Environment]::SetEnvironmentVariable('Path', ($p.TrimEnd(';') + ";$Dir"), 'Machine')
    }
    if (($env:Path -split ';') -notcontains $Dir) { $env:Path += ";$Dir" }
}
function Update-SessionPath {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}
function Invoke-Installer([string]$File, [string]$Arguments) {
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "Installer exited with code $($p.ExitCode)" }
    if ($p.ExitCode -eq 3010) { $script:RestartNeeded = $true }
}

Write-Host "HQ-AUTO1 prerequisites - running on $env:COMPUTERNAME as $env:USERDOMAIN\$env:USERNAME" -ForegroundColor Green
if ($env:COMPUTERNAME -ne 'HQ-AUTO1') { Write-Warning "This server is called $env:COMPUTERNAME, not HQ-AUTO1. Did step 2 (rename + restart) run?" }

# ------------------------------------------------------------------ 1. Folders
Invoke-Step 'Folders, locked-down permissions and PATH' {
    # Drive roots let ordinary users create folders/files that inherit write access. Anything in these
    # folders runs as SYSTEM or the agent gMSA, so a writable folder = a way to take over the server
    # (and, with DC rights, the domain). Remove inheritance: Administrators + SYSTEM only.
    # The agent gMSA gets its own access in step 5. Users get read on C:\Tools so the tools run for everyone.
    $admins = '*S-1-5-32-544'; $system = '*S-1-5-18'; $users = '*S-1-5-32-545'
    foreach ($d in $ToolsDir, $ScriptsDir, $OutputDir, $AgentDir) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        $grants = @("${admins}:(OI)(CI)F", "${system}:(OI)(CI)F")
        if ($d -eq $ToolsDir) { $grants += "${users}:(OI)(CI)RX" }
        & icacls.exe $d /inheritance:r /grant:r @grants /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "icacls failed on $d" }
    }
    Add-MachinePath $ToolsDir
    "$ToolsDir (on PATH, users read-only), $ScriptsDir, $OutputDir, $AgentDir (admins + SYSTEM only)"
}

# ------------------------------------------------------------------ 2. RSAT
Invoke-Step 'RSAT: AD DS, AD PowerShell, DNS, GPMC, DFS' {
    $want = 'RSAT-AD-PowerShell','RSAT-ADDS-Tools','RSAT-DNS-Server','GPMC','RSAT-DFS-Mgmt-Con'
    $missing = @(Get-WindowsFeature -Name $want | Where-Object { -not $_.Installed } | ForEach-Object Name)
    if (-not $missing.Count) { return 'SKIP - all installed' }
    $r = Install-WindowsFeature -Name $missing
    if (-not $r.Success) { throw "Install-WindowsFeature failed: $($r.ExitCode)" }
    if ($r.RestartNeeded -eq 'Yes') { $script:RestartNeeded = $true }
    "installed: $($missing -join ', ')"
}

# ------------------------------------------------------------------ 3. PowerShell 7
Invoke-Step 'PowerShell 7' {
    if (Test-Path $Pwsh) { return "SKIP - $(& $Pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()')" }
    # Latest stable release MSI from the official PowerShell GitHub repo.
    # USE_MU/ENABLE_MU = keep it patched through Microsoft Update; remoting endpoint not registered.
    $rel   = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest' -UseBasicParsing
    $asset = $rel.assets | Where-Object { $_.name -match '^PowerShell-[\d\.]+-win-x64\.msi$' } | Select-Object -First 1
    if (-not $asset) { throw "No win-x64 MSI found in release $($rel.tag_name)" }
    $file = Save-Download $asset.browser_download_url $asset.name
    Invoke-Installer 'msiexec.exe' "/i `"$file`" /quiet /norestart ADD_PATH=1 USE_MU=1 ENABLE_MU=1 REGISTER_MANIFEST=1 ENABLE_PSREMOTING=0"
    if (-not (Test-Path $Pwsh)) { throw 'pwsh.exe not found after install' }
    Update-SessionPath
    "installed $(& $Pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()')"
}

# ------------------------------------------------------------------ 4. Git
Invoke-Step 'Git for Windows' {
    if (Test-Path $Git) { return "SKIP - $(& $Git --version)" }
    $rel   = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -UseBasicParsing
    $asset = $rel.assets | Where-Object { $_.name -match '^Git-[\d\.]+-64-bit\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw 'Could not find the 64-bit Git installer in the latest release' }
    $file = Save-Download $asset.browser_download_url $asset.name
    Invoke-Installer $file '/VERYSILENT /NORESTART /NOCANCEL /SP- /SUPPRESSMSGBOXES'
    Update-SessionPath
    & $Git config --system core.longpaths true
    "installed $(& $Git --version)"
}

# ------------------------------------------------------------------ 5. Azure CLI
Invoke-Step 'Azure CLI + azure-devops extension' {
    $note = ''
    if (-not (Test-Path $AzCmd)) {
        $file = Save-Download 'https://aka.ms/installazurecliwindowsx64' 'azure-cli.msi'
        Invoke-Installer 'msiexec.exe' "/i `"$file`" /quiet /norestart"
        Update-SessionPath
        $note = 'installed; '
    } else { $note = 'present; ' }
    & $AzCmd config set extension.use_dynamic_install=yes_without_prompt --only-show-errors | Out-Null
    & $AzCmd extension add --name azure-devops --upgrade --yes --only-show-errors | Out-Null
    $ver = (& $AzCmd version --output json | ConvertFrom-Json).'azure-cli'
    "$note az $ver with azure-devops extension"
}

# ------------------------------------------------------------------ 6. Kubernetes tools
Invoke-Step 'kubectl + kubelogin' {
    if ((Test-Path "$ToolsDir\kubectl.exe") -and (Test-Path "$ToolsDir\kubelogin.exe")) { return 'SKIP - present in C:\Tools' }
    if (-not (Test-Path $AzCmd)) { throw 'Azure CLI missing - needed to install kubectl/kubelogin' }
    & $AzCmd aks install-cli --install-location "$ToolsDir\kubectl.exe" --kubelogin-install-location "$ToolsDir\kubelogin.exe" --only-show-errors
    if (-not (Test-Path "$ToolsDir\kubectl.exe")) { throw 'kubectl.exe not found after install' }
    'installed to C:\Tools'
}
Invoke-Step 'helm' {
    if (Test-Path "$ToolsDir\helm.exe") { return 'SKIP - present in C:\Tools' }
    $tag  = (Invoke-RestMethod -Uri 'https://api.github.com/repos/helm/helm/releases/latest' -UseBasicParsing).tag_name
    $zip  = Save-Download "https://get.helm.sh/helm-$tag-windows-amd64.zip" 'helm.zip'
    $dest = Join-Path $Temp 'helm'
    Expand-Archive -Path $zip -DestinationPath $dest -Force
    Copy-Item (Join-Path $dest 'windows-amd64\helm.exe') "$ToolsDir\helm.exe" -Force
    "installed helm $tag"
}

# ------------------------------------------------------------------ 7. PowerShell modules
if (-not $SkipModules) {
    Invoke-Step 'PowerShellGet / NuGet / PSGallery trust' {
        if (-not (Get-PackageProvider -ListAvailable -Name NuGet -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' })) {
            Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers | Out-Null
        }
        if ((Get-PSRepository -Name PSGallery).InstallationPolicy -ne 'Trusted') { Set-PSRepository -Name PSGallery -InstallationPolicy Trusted }
        'NuGet provider present, PSGallery trusted'
    }

    # Installed for All Users under Windows PowerShell; PowerShell 7 also reads this location.
    $modules = 'Az','Microsoft.Graph','Microsoft.Graph.Beta','ExchangeOnlineManagement','ImportExcel',
               'PSScriptAnalyzer','Microsoft.PowerShell.SecretManagement','Microsoft.PowerShell.SecretStore'
    foreach ($m in $modules) {
        Invoke-Step "Module $m" {
            $have = Get-Module -ListAvailable -Name $m | Sort-Object Version -Descending | Select-Object -First 1
            if ($have) { return "SKIP - $($have.Version) present (use Update-Module to upgrade)" }
            Install-Module -Name $m -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
            "installed $((Get-Module -ListAvailable -Name $m | Sort-Object Version -Descending | Select-Object -First 1).Version)"
        }
    }

    # PnP.PowerShell requires PowerShell 7 - install it from pwsh
    Invoke-Step 'Module PnP.PowerShell (PowerShell 7)' {
        if (-not (Test-Path $Pwsh)) { throw 'PowerShell 7 missing' }
        $cmd = @'
$ErrorActionPreference = 'Stop'
$m = Get-Module -ListAvailable PnP.PowerShell | Sort-Object Version -Descending | Select-Object -First 1
if ($m) { "SKIP - $($m.Version) present" }
else {
    Set-PSRepository PSGallery -InstallationPolicy Trusted
    Install-Module PnP.PowerShell -Scope AllUsers -Force
    "installed $((Get-Module -ListAvailable PnP.PowerShell | Sort-Object Version -Descending | Select-Object -First 1).Version)"
}
'@
        # -EncodedCommand avoids Windows PowerShell 5.1 stripping quotes when calling pwsh.exe
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        $out = & $Pwsh -NoProfile -NonInteractive -EncodedCommand $enc
        if ($LASTEXITCODE -ne 0) { throw "pwsh exited $LASTEXITCODE : $out" }
        "$out"
    }
}

# ------------------------------------------------------------------ 8. Hardening
if (-not $SkipHardening) {
    Invoke-Step 'PowerShell script-block + module logging' {
        $base = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell'
        New-Item -Path "$base\ScriptBlockLogging" -Force | Out-Null
        Set-ItemProperty -Path "$base\ScriptBlockLogging" -Name EnableScriptBlockLogging -Value 1 -Type DWord
        New-Item -Path "$base\ModuleLogging\ModuleNames" -Force | Out-Null
        Set-ItemProperty -Path "$base\ModuleLogging" -Name EnableModuleLogging -Value 1 -Type DWord
        Set-ItemProperty -Path "$base\ModuleLogging\ModuleNames" -Name '*' -Value '*' -Type String
        'enabled (events in Microsoft-Windows-PowerShell/Operational) - prefer setting this by GPO long-term'
    }
    Invoke-Step 'Event log sizes' {
        & wevtutil.exe sl Security /ms:1073741824
        & wevtutil.exe sl 'Microsoft-Windows-PowerShell/Operational' /ms:268435456
        & wevtutil.exe sl 'Windows PowerShell' /ms:134217728
        'Security 1 GB, PowerShell/Operational 256 MB, Windows PowerShell 128 MB'
    }
    Invoke-Step 'Remove SMB1' {
        $f = Get-WindowsFeature -Name FS-SMB1
        if (-not $f.Installed) { return 'SKIP - not installed' }
        $r = Uninstall-WindowsFeature -Name FS-SMB1
        if ($r.RestartNeeded -eq 'Yes') { $script:RestartNeeded = $true }
        'removed'
    }
    Invoke-Step 'Disable Print Spooler' {
        $s = Get-Service -Name Spooler -ErrorAction SilentlyContinue
        if (-not $s) { return 'SKIP - not present' }
        if ($s.StartType -eq 'Disabled' -and $s.Status -eq 'Stopped') { return 'SKIP - already disabled' }
        Stop-Service -Name Spooler -Force
        Set-Service  -Name Spooler -StartupType Disabled
        'stopped and disabled (not needed on an automation server; reduces attack surface)'
    }
    Invoke-Step 'Windows Firewall on (all profiles)' {
        Set-NetFirewallProfile -Profile Domain, Private, Public -Enabled True
        'enabled'
    }
    Invoke-Step 'Execution policy RemoteSigned (machine)' {
        Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope LocalMachine -Force
        'RemoteSigned'
    }
    Invoke-Step 'Long paths' {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -Value 1 -Type DWord
        'enabled'
    }
}

# ------------------------------------------------------------------ 9. Verify
Update-SessionPath
Write-Host "`n==== Installed versions ====" -ForegroundColor Cyan
$checks = [ordered]@{
    'Windows PowerShell' = { $PSVersionTable.PSVersion.ToString() }
    'PowerShell 7'       = { & $Pwsh -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' }
    'Git'                = { (& $Git --version) -replace 'git version ' }
    'Azure CLI'          = { (& $AzCmd version --output json | ConvertFrom-Json).'azure-cli' }
    'kubectl'            = { ((& "$ToolsDir\kubectl.exe" version --client --output=json) | ConvertFrom-Json).clientVersion.gitVersion }
    'kubelogin'          = { ((& "$ToolsDir\kubelogin.exe" --version) | Select-String 'git hash|v\d' | Select-Object -First 1).ToString().Trim() }
    'helm'               = { & "$ToolsDir\helm.exe" version --short }
    'repadmin / dcdiag'  = { if ((Get-Command repadmin.exe -EA SilentlyContinue) -and (Get-Command dcdiag.exe -EA SilentlyContinue)) { 'present' } else { 'MISSING' } }
    'ActiveDirectory'    = { (Get-Module -ListAvailable ActiveDirectory | Select-Object -First 1).Version.ToString() }
    'GroupPolicy'        = { (Get-Module -ListAvailable GroupPolicy | Select-Object -First 1).Version.ToString() }
}
foreach ($k in $checks.Keys) {
    $v = try { & $checks[$k] } catch { 'not found' }
    Write-Host ("  {0,-20} {1}" -f $k, $v)
}

Write-Host "`n==== Summary ====" -ForegroundColor Cyan
$Summary | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
$failed = @($Summary | Where-Object Result -eq 'FAILED')
if ($failed.Count) { Write-Host "$($failed.Count) step(s) FAILED - fix and re-run this script (completed steps are skipped)." -ForegroundColor Red }
else               { Write-Host 'All steps completed.' -ForegroundColor Green }
Write-Host 'Manual: install the Veeam Backup & Replication Console (for the Veeam PowerShell module).' -ForegroundColor Yellow
if ($script:RestartNeeded) { Write-Host 'A RESTART IS REQUIRED before step 5.' -ForegroundColor Yellow }
Write-Host "Log: $LogFile"
Stop-Transcript | Out-Null
