param([switch]$DryRun)

$ZabbixUrl = "http://10.10.5.54/api_jsonrpc.php"
# API token is kept outside the repo: $env:ZABBIX_API_TOKEN, or %USERPROFILE%\.cabi-secrets\zabbix-token.txt
$Token = $env:ZABBIX_API_TOKEN
if (-not $Token) {
    $tokenFile = Join-Path $env:USERPROFILE '.cabi-secrets\zabbix-token.txt'
    if (Test-Path -LiteralPath $tokenFile) { $Token = (Get-Content -LiteralPath $tokenFile -Raw).Trim() }
}
if (-not $Token) { throw "No Zabbix API token. Set `$env:ZABBIX_API_TOKEN or create $env:USERPROFILE\.cabi-secrets\zabbix-token.txt" }

# Keep = the entry to retain, Delete = the duplicate to remove
$Pairs = @(
    @{ Keep = "STAGINGDB01.cabi.org";     Delete = "STAGINGDB01" },
    @{ Keep = "UK-BS1.cabi.org";          Delete = "UK-BS1.cabi.org - Dream" },
    @{ Keep = "UK-BS2.cabi.org";          Delete = "UK-BS2.cabi.org - Prophix" },
    @{ Keep = "UK-BS3-DB.cabi.org";       Delete = "UK-BS3-DB.cabi.org - Timesheet DB" },
    @{ Keep = "UK-BS3-WEB.cabi.org";      Delete = "UK-BS3-WEB.cabi.org - Timesheet WEB" }
)

function Invoke-Zbx($method, $params) {
    $body = @{ jsonrpc = "2.0"; method = $method; params = $params; id = 1 } |
            ConvertTo-Json -Depth 10
    $r = Invoke-RestMethod -Uri $ZabbixUrl -Method Post -Body $body `
         -ContentType "application/json-rpc" `
         -Headers @{ Authorization = "Bearer $($Token.Trim())" }
    if ($r.error) { throw "$method failed: $($r.error.message) $($r.error.data)" }
    return $r.result
}

$names = $Pairs | ForEach-Object { $_.Keep; $_.Delete }
$found = Invoke-Zbx "host.get" @{
    filter           = @{ name = @($names) }
    output           = @("hostid","name")
    selectInterfaces = @("ip")
}

$byName = @{}
foreach ($h in $found) { $byName[$h.name] = $h }

$deleteIds = @()
foreach ($p in $Pairs) {
    $k = $byName[$p.Keep]; $d = $byName[$p.Delete]

    if (-not $k -or -not $d) {
        Write-Warning "SKIP: can't find both '$($p.Keep)' and '$($p.Delete)'"; continue
    }

    $kIp = ($k.interfaces.ip | Sort-Object -Unique) -join ','
    $dIp = ($d.interfaces.ip | Sort-Object -Unique) -join ','

    if ($kIp -ne $dIp) {
        Write-Warning "SKIP: IPs differ for '$($p.Keep)' ($kIp) and '$($p.Delete)' ($dIp). Check by hand."
        continue
    }

    Write-Host "DELETE: '$($p.Delete)'  (keeping '$($p.Keep)', IP $kIp)"
    $deleteIds += $d.hostid
}

if ($DryRun -or -not $deleteIds) {
    Write-Host "`nDry run or nothing to delete. No changes made."; return
}

Invoke-Zbx "host.delete" @($deleteIds) | Out-Null
Write-Host "`nDeleted $($deleteIds.Count) hosts."