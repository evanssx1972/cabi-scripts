param(
    [switch]$DryRun,
    [switch]$Sample    # import only 2 devices per type, for a first test
)

$ZabbixUrl = "http://10.10.5.54/api_jsonrpc.php"
# API token is kept outside the repo: $env:ZABBIX_API_TOKEN, or %USERPROFILE%\.cabi-secrets\zabbix-token.txt
$Token = $env:ZABBIX_API_TOKEN
if (-not $Token) {
    $tokenFile = Join-Path $env:USERPROFILE '.cabi-secrets\zabbix-token.txt'
    if (Test-Path -LiteralPath $tokenFile) { $Token = (Get-Content -LiteralPath $tokenFile -Raw).Trim() }
}
if (-not $Token) { throw "No Zabbix API token. Set `$env:ZABBIX_API_TOKEN or create $env:USERPROFILE\.cabi-secrets\zabbix-token.txt" }
$CsvPath   = "C:\temp\wug-devices.csv"
$SnmpComm  = if ($env:ZABBIX_SNMP_COMMUNITY) { $env:ZABBIX_SNMP_COMMUNITY } else { throw "Set `$env:ZABBIX_SNMP_COMMUNITY" }

function Invoke-Zbx($method, $params, [switch]$NoAuth) {
    $body = @{ jsonrpc = "2.0"; method = $method; params = $params; id = 1 } |
            ConvertTo-Json -Depth 10
    $headers = @{}
    if (-not $NoAuth) { $headers["Authorization"] = "Bearer $($Token.Trim())" }
    $r = Invoke-RestMethod -Uri $ZabbixUrl -Method Post -Body $body `
         -ContentType "application/json-rpc" -Headers $headers
    if ($r.error) { throw "$method failed: $($r.error.message) $($r.error.data)" }
    return $r.result
}

# --- Connection and token test ---
Write-Host "Zabbix API version: $(Invoke-Zbx 'apiinfo.version' @{} -NoAuth)"
$null = Invoke-Zbx "hostgroup.get" @{ output = @("groupid"); limit = 1 }
Write-Host "Token OK"

# --- Type -> templates / interface mapping ---
$map = @{
    Switch   = @{ Templates = @("Generic by SNMP");                              Iface = "snmp"  }
    Firewall = @{ Templates = @("Generic by SNMP");                              Iface = "snmp"  }
    Snmp     = @{ Templates = @("Generic by SNMP");                              Iface = "snmp"  }
    iDRAC    = @{ Templates = @("Dell iDRAC by SNMP");                           Iface = "snmp"  }
    Windows  = @{ Templates = @("Windows by Zabbix agent active", "ICMP Ping");  Iface = "agent" }
    Other    = @{ Templates = @("ICMP Ping");                                    Iface = "agent" }
}

$templateIds = @{}
$groupIds    = @{}

function Get-TemplateId($name) {
    if (-not $templateIds[$name]) {
        $t = Invoke-Zbx "template.get" @{ filter = @{ host = @($name) }; output = @("templateid") }
        if (-not $t) { throw "Template not found: $name" }
        $templateIds[$name] = $t[0].templateid
    }
    $templateIds[$name]
}

function Get-GroupId($name) {
    if (-not $groupIds[$name]) {
        $g = Invoke-Zbx "hostgroup.get" @{ filter = @{ name = @($name) }; output = @("groupid") }
        if ($g) { $groupIds[$name] = $g[0].groupid }
        else    { $groupIds[$name] = (Invoke-Zbx "hostgroup.create" @{ name = $name }).groupids[0] }
    }
    $groupIds[$name]
}

# --- Load the WUG export (first line is a title row, so skip it) ---
$rows = Get-Content $CsvPath | Select-Object -Skip 1 | ConvertFrom-Csv | ForEach-Object {
    $role = ($_.'Device Role'      -replace '^null$','').Trim()
    $os   = ($_.'Operating System' -replace '^null$','').Trim()

    $type = if     ($role -match 'Firewall')                                          { 'Firewall' }
            elseif ($role -match '^iDRAC$')                                           { 'iDRAC'    }
            elseif ($role -match '^(Switch|Router)$' -or $os -match 'Cisco IOS')      { 'Switch'   }
            elseif ($role -match 'SAN|NAS|UPS|Flowmon')                               { 'Snmp'     }
            elseif ($role -match 'Windows|Domain Controller' -or $os -match 'Windows'){ 'Windows'  }
            else                                                                      { 'Other'    }

    [pscustomobject]@{
        Name    = $_.'Display Name'
        Address = $_.'IP Address'
        Group   = if ($role) { $role } else { 'WUG Import' }
        Type    = $type
    }
}

Write-Host "`nDevices by type:"
$rows | Group-Object Type | Select-Object Count, Name | Format-Table -AutoSize

if ($Sample) {
    $rows = $rows | Group-Object Type | ForEach-Object { $_.Group | Select-Object -First 2 }
    Write-Host "SAMPLE MODE: importing $($rows.Count) devices`n"
}

# --- Import ---
$created = 0; $skipped = 0; $failed = 0

foreach ($d in $rows) {
    try {
        if (-not $d.Name -or -not $d.Address -or $d.Address -eq 'null') {
            Write-Warning "Skipping row with missing name/address: '$($d.Name)'"
            $failed++; continue
        }

        $m = $map[$d.Type]

        # Zabbix technical host names allow letters, numbers, space . _ -
        $hostName = ($d.Name -replace '[^\w\. -]', '_').Trim()

        if (Invoke-Zbx "host.get" @{ filter = @{ host = @($hostName) }; output = @("hostid") }) {
            Write-Host "SKIP (exists): $hostName"; $skipped++; continue
        }

        if ($m.Iface -eq "snmp") {
            $iface  = @{ type = 2; main = 1; useip = 1; ip = $d.Address; dns = ""; port = "161"
                         details = @{ version = 2; bulk = 1; community = '{$SNMP_COMMUNITY}' } }
            $macros = @(@{ macro = '{$SNMP_COMMUNITY}'; value = $SnmpComm; type = 1 })
        } else {
            $iface  = @{ type = 1; main = 1; useip = 1; ip = $d.Address; dns = ""; port = "10050" }
            $macros = @()
        }

        if ($DryRun) {
            Write-Host "DRYRUN: $hostName ($($d.Address)) group=$($d.Group) type=$($d.Type) templates=$($m.Templates -join '+')"
            continue
        }

        $params = @{
            host       = $hostName
            name       = $d.Name
            interfaces = @($iface)
            groups     = @(@{ groupid = (Get-GroupId $d.Group) })
            templates  = @($m.Templates | ForEach-Object { @{ templateid = (Get-TemplateId $_) } })
        }
        if ($macros.Count) { $params.macros = $macros }

        Invoke-Zbx "host.create" $params | Out-Null
        Write-Host "CREATED: $hostName"; $created++
    }
    catch {
        Write-Warning "FAILED: $($d.Name) - $($_.Exception.Message)"; $failed++
    }
}

Write-Host "`nDone. Created: $created  Skipped: $skipped  Failed: $failed"