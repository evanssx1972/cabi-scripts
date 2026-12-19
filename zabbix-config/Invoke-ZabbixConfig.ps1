<#
.SYNOPSIS
    Applies the CABI Zabbix configuration in cabi-zabbix-config.psd1 through the Zabbix API.

.DESCRIPTION
    Stages (run in this order; each is safe to re-run):
      Groups     Creates the host groups (and their parent groups).
      Classify   Works out each host's type group, site group and env/site/role/owner tags,
                 adds the groups, merges the tags, and sets per-site host macros.
                 Always writes a CSV of what it decided - review it before applying.
      Templates  Creates/updates the CABI wrapper templates (stock template nested inside,
                 CABI threshold macros on top, extra service exclusions).
      PingOnly   For hosts matching PingOnlyRules (e.g. Meraki kit, iDRACs at a site), unlinks and
                 clears every '... by SNMP' template and makes sure ICMP Ping is linked.
      Swap       Moves hosts from the stock template to the wrapper: UNLINK AND CLEAR the
                 stock template (its history is deleted), then link the wrapper.
                 Never part of 'All' - name it explicitly. Use -Limit for batches.
      Discovery  Creates/updates the discovery rules (and the global SNMP macro they need).
      Dashboard  Creates/updates the CABI operations dashboard.

    Use -WhatIf on any run to see what would change without changing anything.
    Groups are only ever ADDED to hosts; nothing is removed from existing groups.

.EXAMPLE
    # Preview everything except the template swap, and write the classification CSV
    .\Invoke-ZabbixConfig.ps1 -ApiToken $t -WhatIf

.EXAMPLE
    # Apply groups + classification only
    .\Invoke-ZabbixConfig.ps1 -ApiToken $t -Stage Groups, Classify

.EXAMPLE
    # Swap one named host, then 5 more, then the rest
    .\Invoke-ZabbixConfig.ps1 -Stage Swap -HostName HQ-APP001
    .\Invoke-ZabbixConfig.ps1 -ApiToken $t -Stage Templates, Swap -Limit 5
    .\Invoke-ZabbixConfig.ps1 -ApiToken $t -Stage Swap
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ApiToken,                 # leave out to be prompted (hidden input)
    [ValidateSet('All', 'Groups', 'Classify', 'Templates', 'PingOnly', 'Swap', 'Discovery', 'Dashboard')]
    [string[]]$Stage = 'All',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'cabi-zabbix-config.psd1'),
    [string]$ZabbixUrl,
    [int]$Limit = 0,
    [string[]]$HostName,               # Swap: only these hosts (technical names, wildcards allowed)
    [string]$ReportPath = (Join-Path $PWD "zabbix-classify-$(Get-Date -Format yyyyMMdd-HHmm).csv")
)

$ErrorActionPreference = 'Stop'
$script:Cmd = $PSCmdlet
$cfg = Import-PowerShellDataFile -Path $ConfigPath
if (-not $ZabbixUrl) { $ZabbixUrl = $cfg.ZabbixUrl }
if (-not $ApiToken -or $ApiToken -match '[<>]' -or $ApiToken.Trim().Length -lt 32) {
    $sec = Read-Host 'Zabbix API token (input hidden)' -AsSecureString
    $ApiToken = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
$ApiToken = $ApiToken.Trim()

$order = 'Groups', 'Classify', 'Templates', 'PingOnly', 'Swap', 'Discovery', 'Dashboard'
$wanted = if ($Stage -contains 'All') { @('Groups', 'Classify', 'Templates', 'PingOnly', 'Discovery', 'Dashboard') + @($Stage | Where-Object { $_ -eq 'Swap' }) } else { $Stage }
$run = $order | Where-Object { $wanted -contains $_ }

# ======================================================================= helpers
function Invoke-ZbxApi {
    param([string]$Method, $Params)
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 } | ConvertTo-Json -Depth 12
    $r = Invoke-RestMethod -Uri $ZabbixUrl -Method Post -ContentType 'application/json-rpc' `
            -Headers @{ Authorization = "Bearer $ApiToken" } -Body $body
    if ($r.error) { throw "Zabbix API $Method failed: $($r.error.message) $($r.error.data)" }
    $r.result
}
function Should([string]$Target, [string]$Action) { $script:Cmd.ShouldProcess($Target, $Action) }
function Write-Stage([string]$Name) { Write-Host "`n=== $Name ===" -ForegroundColor Cyan }

$script:Groups = @{}
function Update-GroupCache { Invoke-ZbxApi 'hostgroup.get' @{ output = @('groupid', 'name') } | ForEach-Object { $script:Groups[$_.name] = $_.groupid } }

function Get-WithParents([string]$Name) {
    $parts = $Name -split '/'
    for ($i = 1; $i -le $parts.Count; $i++) { ($parts | Select-Object -First $i) -join '/' }
}
$script:Planned = @{}
function Confirm-HostGroup([string]$Name) {
    foreach ($n in (Get-WithParents $Name)) {
        if ($script:Groups.ContainsKey($n) -or $script:Planned.ContainsKey($n)) { continue }
        $script:Planned[$n] = $true
        if (Should "host group '$n'" 'Create') {
            $script:Groups[$n] = (Invoke-ZbxApi 'hostgroup.create' @{ name = $n }).groupids[0]
            Write-Host "  + group $n" -ForegroundColor Green
        }
    }
    $script:Groups[$Name]
}
function Get-TemplateId([string]$HostName) {
    $t = Invoke-ZbxApi 'template.get' @{ output = @('templateid'); filter = @{ host = @($HostName) } }
    if ($t) { $t[0].templateid }
}
function Get-ShortName([string]$Name) { (($Name -replace '\s*_iOmart_\s*', '') -split '\.')[0].Trim() }

try { Update-GroupCache }
catch {
    if ($_.Exception.Message -match 'Session terminated|Not authori[sz]ed') {
        throw "Zabbix rejected the API token (wrong, expired or revoked). Create one under Users > API tokens and run again without -ApiToken to be prompted."
    }
    throw
}

# ======================================================================= Groups
if ($run -contains 'Groups') {
    Write-Stage 'Groups'
    $missing = @($cfg.HostGroups | ForEach-Object { Get-WithParents $_ } | Where-Object { -not $script:Groups.ContainsKey($_) } | Select-Object -Unique)
    if (-not $missing) { Write-Host '  All groups already exist.' -ForegroundColor DarkGray }
    foreach ($g in $cfg.HostGroups) { Confirm-HostGroup $g | Out-Null }
}

# ======================================================================= Classify
if ($run -contains 'Classify') {
    Write-Stage 'Classify'
    $overrides = @{}
    $ovPath = Join-Path (Split-Path $ConfigPath) $cfg.OverridesCsv
    if (Test-Path $ovPath) {
        Import-Csv $ovPath | ForEach-Object { $overrides[$_.Host] = $_ }
        Write-Host "  Loaded $($overrides.Count) overrides from $ovPath"
    }

    $hosts = Invoke-ZbxApi 'host.get' @{
        output = @('hostid', 'host', 'name', 'status')
        selectHostGroups = @('groupid', 'name')
        selectParentTemplates = @('templateid', 'host')
        selectInterfaces = @('ip', 'main', 'type')
        selectTags = @('tag', 'value')
        selectMacros = @('hostmacroid', 'macro', 'value')
    }
    Write-Host "  $(@($hosts).Count) hosts"

    $addMap = @{}; $tagUpdates = @(); $macroCreates = @(); $macroUpdates = @(); $report = @()
    foreach ($h in $hosts) {
        $short = Get-ShortName $h.host
        $if = $h.interfaces | Where-Object main -eq '1' | Select-Object -First 1
        if (-not $if) { $if = $h.interfaces | Select-Object -First 1 }
        $ip = $if.ip
        $tpls = @($h.parentTemplates | ForEach-Object { $_.host })
        $cur = @($h.hostgroups | ForEach-Object { $_.name })
        $want = [System.Collections.Generic.List[string]]::new()
        $addWant = { param($g) if ($g -and -not $want.Contains($g)) { $want.Add($g) } }

        foreach ($t in $tpls) { if ($cfg.TemplateTypeMap.ContainsKey($t)) { & $addWant $cfg.TemplateTypeMap[$t] } }
        foreach ($g in ($cur | Where-Object { $_ -notmatch '^(CABI|Site|Discovered|Templates)(/|$)' })) {
            foreach ($m in $cfg.ImportGroupMap) { if ($g -match $m.Match) { & $addWant $m.Group } }
        }
        $role = $null
        foreach ($r in $cfg.NameRules) {
            $subject = if ($r.FullName) { $h.host } else { $short }
            if ($subject -match $r.Match) {
                if ($r.Group) { & $addWant $r.Group }
                if (-not $role -and $r.Role) { $role = $r.Role }
            }
        }

        $site = $null
        if ($h.host -like "*$($cfg.IOmartNameMarker)*" -or $h.name -like "*$($cfg.IOmartNameMarker)*") { $site = 'UK-iOmart' }
        if (-not $site) { foreach ($r in $cfg.SiteNameRules) { if ($short -match $r.Match -or $h.host -match $r.Match -or $h.name -match $r.Match) { $site = $r.Site; break } } }
        if (-not $site -and $ip) { foreach ($r in $cfg.SiteIpRules) { if ($ip -match $r.Match) { $site = $r.Site; break } } }

        $envTag = $cfg.DefaultEnv
        foreach ($r in $cfg.EnvRules) { if ($short -match $r.Match) { $envTag = $r.Env; break } }

        $ov = $overrides[$h.host]; if (-not $ov) { $ov = $overrides[$short] }
        if ($ov) {
            if ($ov.AddGroups) { $ov.AddGroups -split ';' | ForEach-Object { & $addWant $_.Trim() } }
            if ($ov.Site) { $site = $ov.Site }
            if ($ov.Env) { $envTag = $ov.Env }
            if ($ov.Role) { $role = $ov.Role }
        }
        if ($site) { & $addWant "Site/$site" }
        $allGroups = @($cur) + @($want)
        if (-not ($allGroups | Where-Object { $_ -like 'CABI/*' })) {
            $fallback = if ($role -and $cfg.RoleFallbackGroup) { $cfg.RoleFallbackGroup } else { 'CABI/Other' }
            & $addWant $fallback; $allGroups += $fallback
        }
        $owner = if ($allGroups | Where-Object { $cfg.SecurityOwnedGroups -contains $_ }) { 'security' } else { 'systems' }
        if ($ov -and $ov.Owner) { $owner = $ov.Owner }

        # groups to add
        $add = @($want | Where-Object { $cur -notcontains $_ })
        foreach ($g in $add) { if (-not $addMap.ContainsKey($g)) { $addMap[$g] = [System.Collections.Generic.List[string]]::new() }; $addMap[$g].Add($h.hostid) }

        # tags: keep unmanaged tags, set managed ones that have a value
        $managed = [ordered]@{ env = $envTag; site = $site; role = $role; owner = $owner }
        $setKeys = @($managed.Keys | Where-Object { $managed[$_] })
        $newTags = @($h.tags | Where-Object { $setKeys -notcontains $_.tag } | ForEach-Object { @{ tag = $_.tag; value = $_.value } })
        foreach ($k in $setKeys) { $newTags += @{ tag = $k; value = [string]$managed[$k] } }
        $sig = { param($list) ($list | ForEach-Object { "$($_.tag)=$($_.value)" } | Sort-Object) -join ';' }
        $tagsChanged = (& $sig $h.tags) -ne (& $sig $newTags)
        if ($tagsChanged) { $tagUpdates += @{ hostid = $h.hostid; host = $h.host; tags = $newTags } }

        # site host macros
        $macroNotes = @()
        if ($site -and $cfg.SiteHostMacros.ContainsKey($site)) {
            foreach ($m in $cfg.SiteHostMacros[$site].GetEnumerator()) {
                $ex = $h.macros | Where-Object macro -eq $m.Key
                if (-not $ex) { $macroCreates += @{ hostid = $h.hostid; host = $h.host; macro = $m.Key; value = $m.Value }; $macroNotes += "+$($m.Key)" }
                elseif ($ex.value -ne $m.Value) { $macroUpdates += @{ hostmacroid = $ex.hostmacroid; host = $h.host; macro = $m.Key; value = $m.Value }; $macroNotes += "~$($m.Key)" }
            }
        }

        $report += [pscustomobject]@{
            Host = $h.host; VisibleName = $h.name; IP = $ip; Site = $site; Env = $envTag; Role = $role; Owner = $owner
            AddGroups = $add -join '; '; CurrentGroups = $cur -join '; '; Templates = $tpls -join '; '
            TagsChanged = $tagsChanged; Macros = $macroNotes -join ' '
        }
    }

    $report | Sort-Object Site, Host | Export-Csv $ReportPath -NoTypeInformation -WhatIf:$false
    $noSite = @($report | Where-Object { -not $_.Site })
    $other = @($report | Where-Object { $_.AddGroups -match 'CABI/Other' })
    Write-Host "  Report: $ReportPath" -ForegroundColor Cyan
    Write-Host "  Hosts gaining groups: $(@($report | Where-Object AddGroups).Count)   tag updates: $($tagUpdates.Count)   macro changes: $($macroCreates.Count + $macroUpdates.Count)"
    if ($noSite) { Write-Host "  No site worked out for $($noSite.Count) hosts - add them to host-overrides.csv:" -ForegroundColor Yellow; $noSite | ForEach-Object { Write-Host "    $($_.Host) ($($_.IP))" -ForegroundColor Yellow } }
    if ($other) { Write-Host "  $($other.Count) hosts fall into CABI/Other (no type found) - see the report." -ForegroundColor Yellow }

    foreach ($g in ($addMap.Keys | Sort-Object)) {
        $gid = Confirm-HostGroup $g
        $ids = $addMap[$g]
        if ($gid -and (Should "$($ids.Count) hosts" "Add to group '$g'")) {
            Invoke-ZbxApi 'hostgroup.massadd' @{ groups = @(@{ groupid = $gid }); hosts = @($ids | ForEach-Object { @{ hostid = $_ } }) } | Out-Null
            Write-Host "  + $($ids.Count) hosts -> $g" -ForegroundColor Green
        }
    }
    foreach ($u in $tagUpdates) {
        if (Should $u.host 'Set tags') { Invoke-ZbxApi 'host.update' @{ hostid = $u.hostid; tags = $u.tags } | Out-Null }
    }
    if ($tagUpdates -and -not $WhatIfPreference) { Write-Host "  Tags updated on $($tagUpdates.Count) hosts" -ForegroundColor Green }
    foreach ($m in $macroCreates) {
        if (Should $m.host "Create macro $($m.macro)=$($m.value)") { Invoke-ZbxApi 'usermacro.create' @{ hostid = $m.hostid; macro = $m.macro; value = $m.value } | Out-Null }
    }
    foreach ($m in $macroUpdates) {
        if (Should $m.host "Set macro $($m.macro)=$($m.value)") { Invoke-ZbxApi 'usermacro.update' @{ hostmacroid = $m.hostmacroid; value = $m.value } | Out-Null }
    }
}

# ======================================================================= Templates
$script:Wrappers = @{}
function Join-ServiceRegex([string]$Base, [string[]]$Extra) {
    $ex = $Extra -join '|'
    if ($Base -match '^\^\(\?:(.*)\)\$$') { return "^(?:$($Matches[1])|$ex)$" }
    if ($Base -match '^\^\((.*)\)\$$') { return "^($($Matches[1])|$ex)$" }
    if ($Base) { return "(?:$Base)|^(?:$ex)$" }
    "^(?:$ex)$"
}
function Get-TemplateMacros([string]$TemplateId) {
    # Macros on a template and every template nested inside it; the nearest definition wins
    $found = @{}; $seen = @{}
    $queue = [System.Collections.Queue]::new(); $queue.Enqueue($TemplateId)
    while ($queue.Count) {
        $id = $queue.Dequeue(); if ($seen[$id]) { continue }; $seen[$id] = $true
        $t = Invoke-ZbxApi 'template.get' @{ templateids = @($id); output = @('host'); selectMacros = @('macro', 'value'); selectParentTemplates = @('templateid') }
        foreach ($m in $t[0].macros) { if (-not $found.ContainsKey($m.macro)) { $found[$m.macro] = $m.value } }
        foreach ($p in $t[0].parentTemplates) { $queue.Enqueue($p.templateid) }
    }
    $found
}
if ($run -contains 'Templates') {
    Write-Stage 'Templates'
    $tg = Invoke-ZbxApi 'templategroup.get' @{ output = @('groupid'); filter = @{ name = @($cfg.TemplateGroup) } }
    $tgId = if ($tg) { $tg[0].groupid } elseif (Should "template group '$($cfg.TemplateGroup)'" 'Create') {
        (Invoke-ZbxApi 'templategroup.create' @{ name = $cfg.TemplateGroup }).groupids[0] }

    foreach ($w in $cfg.WrapperTemplates) {
        $baseId = Get-TemplateId $w.Base
        if (-not $baseId) { throw "Base template '$($w.Base)' not found." }
        $baseMacros = Get-TemplateMacros $baseId
        Write-Host "  '$($w.Base)': $($baseMacros.Count) macros found (including nested templates)"

        $macros = @()
        foreach ($m in $w.Macros.GetEnumerator()) {
            if ($baseMacros.ContainsKey($m.Key)) {
                $macros += @{ macro = $m.Key; value = $m.Value; description = "CABI override (stock: $($baseMacros[$m.Key]))" }
                Write-Host ("  {0,-30} {1,-8} -> {2}" -f $m.Key, $baseMacros[$m.Key], $m.Value)
            } else {
                $stem = ($m.Key -replace '^\{\$|\}$' -split '\.')[0]
                $similar = @($baseMacros.Keys | Where-Object { $_ -like "*$stem*" } | Sort-Object) -join ', '
                Write-Warning "$($m.Key) is not a macro on '$($w.Base)' - skipped.$(if ($similar) { " Similar: $similar" })"
            }
        }
        if ($w.ServiceExclusions) {
            $key = '{$SERVICE.NAME.NOT_MATCHES}'
            if ($baseMacros.ContainsKey($key)) {
                $macros += @{ macro = $key; value = (Join-ServiceRegex $baseMacros[$key] $w.ServiceExclusions); description = 'CABI: stock list plus services that stop normally' }
                Write-Host "  $key  + $($w.ServiceExclusions.Count) services"
            } else { Write-Warning "$key not found on '$($w.Base)' - service exclusions skipped." }
        }

        $wid = Get-TemplateId $w.Name
        if ($wid) {
            if (Should "template '$($w.Name)'" 'Update links and macros') {
                Invoke-ZbxApi 'template.update' @{ templateid = $wid; templates = @(@{ templateid = $baseId }); macros = $macros } | Out-Null
                Write-Host "  Updated '$($w.Name)'" -ForegroundColor Green
            }
        } elseif (Should "template '$($w.Name)'" "Create (nesting '$($w.Base)')") {
            $wid = (Invoke-ZbxApi 'template.create' @{
                host = $w.Name; name = $w.Name
                groups = @(@{ groupid = $tgId }); templates = @(@{ templateid = $baseId }); macros = $macros
                description = "CABI wrapper around '$($w.Base)'. Managed by Invoke-ZabbixConfig.ps1 - change cabi-zabbix-config.psd1, not this template."
            }).templateids[0]
            Write-Host "  Created '$($w.Name)'" -ForegroundColor Green
        }
        $script:Wrappers[$w.Name] = $wid
    }
}

# ======================================================================= PingOnly
if ($run -contains 'PingOnly' -and $cfg.PingOnlyRules) {
    Write-Stage 'PingOnly'
    $icmpId = Get-TemplateId 'ICMP Ping'
    if (-not $icmpId) { throw "Template 'ICMP Ping' not found." }
    $all = Invoke-ZbxApi 'host.get' @{ output = @('hostid', 'host', 'name'); selectHostGroups = @('name'); selectTags = @('tag', 'value'); selectParentTemplates = @('templateid', 'host') }
    $done = 0
    foreach ($h in ($all | Sort-Object name)) {
        $site = ($h.tags | Where-Object tag -eq 'site' | Select-Object -First 1).value
        $groups = @($h.hostgroups | ForEach-Object { $_.name })
        $match = $false
        foreach ($r in $cfg.PingOnlyRules) {
            $siteOk = (-not $r.Site) -or ($r.Site -contains $site)
            $groupOk = (-not $r.Groups) -or @($groups | Where-Object { $r.Groups -contains $_ }).Count
            $nameOk = (-not $r.Match) -or ($h.host -match $r.Match -or $h.name -match $r.Match)
            if ($siteOk -and $groupOk -and $nameOk) { $match = $true; break }
        }
        if (-not $match) { continue }
        $snmp = @($h.parentTemplates | Where-Object { $_.host -like '*by SNMP*' })
        $needIcmp = $h.parentTemplates.templateid -notcontains $icmpId
        if (-not $snmp -and -not $needIcmp) { continue }
        $what = @(); if ($snmp) { $what += "unlink+clear $(($snmp.host) -join ', ')" }; if ($needIcmp) { $what += 'link ICMP Ping' }
        if (-not (Should $h.name ($what -join '; '))) { continue }
        try {
            if ($snmp) { Invoke-ZbxApi 'host.update' @{ hostid = $h.hostid; templates_clear = @($snmp | ForEach-Object { @{ templateid = $_.templateid } }) } | Out-Null }
            if ($needIcmp) { Invoke-ZbxApi 'host.massadd' @{ hosts = @(@{ hostid = $h.hostid }); templates = @(@{ templateid = $icmpId }) } | Out-Null }
            Write-Host "  OK  $($h.name): $($what -join '; ')" -ForegroundColor Green; $done++
        } catch { Write-Host "  FAIL $($h.name): $($_.Exception.Message)" -ForegroundColor Red }
    }
    if (-not $done -and -not $WhatIfPreference) { Write-Host '  Nothing to change.' -ForegroundColor DarkGray }
}

# ======================================================================= Swap
if ($run -contains 'Swap') {
    Write-Stage 'Swap'
    foreach ($w in $cfg.WrapperTemplates) {
        $baseId = Get-TemplateId $w.Base
        $wid = if ($script:Wrappers[$w.Name]) { $script:Wrappers[$w.Name] } else { Get-TemplateId $w.Name }
        if (-not $wid) { Write-Warning "Wrapper '$($w.Name)' doesn't exist yet - run the Templates stage first."; continue }
        $keepIds = @{}
        foreach ($k in $w.KeepWith) { $id = Get-TemplateId $k; if ($id) { $keepIds[$k] = $id } }

        $hosts = @(Invoke-ZbxApi 'host.get' @{ templateids = @($baseId); output = @('hostid', 'host'); selectParentTemplates = @('templateid', 'host') } |
            Where-Object { $_.parentTemplates.templateid -contains $baseId } | Sort-Object host)
        Write-Host "  $($hosts.Count) hosts still on '$($w.Base)'"
        if ($HostName) { $hosts = @($hosts | Where-Object { $cand = $_; $HostName | Where-Object { $cand.host -like $_ } }) }
        if ($Limit -gt 0) { $hosts = @($hosts | Select-Object -First $Limit) }

        foreach ($h in $hosts) {
            if (-not (Should $h.host "Unlink and CLEAR '$($w.Base)', link '$($w.Name)'")) { continue }
            try {
                Invoke-ZbxApi 'host.update' @{ hostid = $h.hostid; templates_clear = @(@{ templateid = $baseId }) } | Out-Null
                $link = @(@{ templateid = $wid })
                foreach ($k in $keepIds.GetEnumerator()) { if ($h.parentTemplates.templateid -notcontains $k.Value) { $link += @{ templateid = $k.Value } } }
                Invoke-ZbxApi 'host.massadd' @{ hosts = @(@{ hostid = $h.hostid }); templates = $link } | Out-Null
                Write-Host "  OK  $($h.host)" -ForegroundColor Green
            } catch { Write-Host "  FAIL $($h.host): $($_.Exception.Message)" -ForegroundColor Red }
        }
    }
}

# ======================================================================= Discovery
if ($run -contains 'Discovery') {
    Write-Stage 'Discovery'
    $mName = $cfg.SnmpDiscoveryMacro
    $gm = Invoke-ZbxApi 'usermacro.get' @{ globalmacro = $true; output = @('globalmacroid'); filter = @{ macro = $mName } }
    if (-not $gm -and (Should $mName 'Create global secret macro')) {
        $sec = Read-Host "SNMP v2c community for discovery (input hidden)" -AsSecureString
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        if (-not $plain) { throw 'No community entered.' }
        Invoke-ZbxApi 'usermacro.createglobal' @{ macro = $mName; value = $plain; type = 1; description = 'Network discovery SNMP checks' } | Out-Null
        $plain = $null
        Write-Host "  Created global secret macro $mName" -ForegroundColor Green
    }
    $common = @{ uniq = 0; host_source = 1; name_source = 0 }
    $dchecks = @(
        @{ type = 12 } + $common                                                                   # ICMP ping
        @{ type = 11; ports = '161'; snmp_community = $mName; key_ = '1.3.6.1.2.1.1.1.0' } + $common  # SNMPv2 sysDescr
        @{ type = 9; ports = '10050'; key_ = 'system.hostname' } + $common                         # Zabbix agent
        @{ type = 8; ports = '3389' } + $common                                                    # TCP RDP
        @{ type = 8; ports = '22' } + $common                                                      # TCP SSH
    )
    foreach ($d in $cfg.DiscoveryRules) {
        $rule = @{
            name = $d.Name; iprange = (($d.IpRange -split '[,\s]+' | Where-Object { $_ }) -join ',')
            delay = $d.Interval; concurrency_max = $d.MaxConcurrent
            status = $(if ($d.Enabled) { 0 } else { 1 }); dchecks = $dchecks
        }
        $ex = Invoke-ZbxApi 'drule.get' @{ output = @('druleid'); filter = @{ name = @($d.Name) } }
        if ($ex) {
            if (Should "discovery rule '$($d.Name)'" "Update ($($rule.iprange))") {
                $rule.druleid = $ex[0].druleid; Invoke-ZbxApi 'drule.update' $rule | Out-Null
                Write-Host "  Updated '$($d.Name)'" -ForegroundColor Green
            }
        } elseif (Should "discovery rule '$($d.Name)'" "Create ($($rule.iprange))") {
            Invoke-ZbxApi 'drule.create' $rule | Out-Null
            Write-Host "  Created '$($d.Name)'" -ForegroundColor Green
        }
    }
}

# ======================================================================= Dashboard
if ($run -contains 'Dashboard') {
    Write-Stage 'Dashboard'
    $db = $cfg.Dashboard
    $scale = 72 / $db.Columns
    $X = { param($n) [int][math]::Floor($n / $scale) }
    $W = { param($n) [int][math]::Max(1, [math]::Floor($n / $scale)) }
    $f = { param($type, $name, $value) @{ type = $type; name = $name; value = $value } }   # 0 int, 1 string, 2 host group

    $siteIds = @($script:Groups.Keys | Where-Object { $_ -like 'Site/*' } | Sort-Object | ForEach-Object { $script:Groups[$_] })
    $cabiId = $script:Groups['CABI']
    if (-not $siteIds -or -not $cabiId) { Write-Warning 'Site/* or CABI groups missing - run the Groups stage first.' }
    else {
        $bySite = @(); $i = 0; foreach ($id in $siteIds) { $bySite += & $f 2 "groupids.$i" $id; $i++ }
        $widgets = @(
            @{ type = 'problemsbysv'; name = 'Problems by site'; x = 0; y = 0; width = (& $W 72); height = 4; fields = $bySite }
            @{ type = 'problems'; name = 'Production problems - High and Disaster'; x = 0; y = 4; width = (& $W 48); height = 10
               fields = @((& $f 2 'groupids.0' $cabiId), (& $f 0 'severities.0' 4), (& $f 0 'severities.1' 5),
                          (& $f 1 'tags.0.tag' 'env'), (& $f 0 'tags.0.operator' 1), (& $f 1 'tags.0.value' 'prod')) }
            @{ type = 'hostavail'; name = 'Host availability'; x = (& $X 48); y = 4; width = (& $W 24); height = 4
               fields = @((& $f 2 'groupids.0' $cabiId), (& $f 0 'interface_type.0' 1), (& $f 0 'interface_type.1' 2)) }
        )
        if ($db.IncludeHoneycomb -and $script:Groups['CABI/Servers/Windows']) {
            $widgets += @{ type = 'honeycomb'; name = 'Disk usage - Windows servers'; x = (& $X 48); y = 8; width = (& $W 24); height = 6
                fields = @((& $f 2 'groupids.0' $script:Groups['CABI/Servers/Windows']), (& $f 1 'items.0' $db.HoneycombItem)) }
        }
        $pages = @(@{ widgets = $widgets })
        $ex = Invoke-ZbxApi 'dashboard.get' @{ output = @('dashboardid'); filter = @{ name = @($db.Name) } }
        if ($ex) {
            if (Should "dashboard '$($db.Name)'" 'Update') {
                Invoke-ZbxApi 'dashboard.update' @{ dashboardid = $ex[0].dashboardid; pages = $pages } | Out-Null
                Write-Host "  Updated '$($db.Name)'" -ForegroundColor Green
            }
        } elseif (Should "dashboard '$($db.Name)'" 'Create') {
            Invoke-ZbxApi 'dashboard.create' @{ name = $db.Name; display_period = 60; auto_start = 1; private = 0; pages = $pages } | Out-Null
            Write-Host "  Created '$($db.Name)'" -ForegroundColor Green
        }
    }
}

Write-Host "`nDone: $($run -join ', ')$(if ($WhatIfPreference) { ' (WhatIf - nothing changed)' })" -ForegroundColor Cyan
