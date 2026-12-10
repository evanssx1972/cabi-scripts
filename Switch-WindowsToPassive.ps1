param(
    [switch]$DryRun,
    [int]$Limit = 0      # e.g. -Limit 3 to try it on 3 hosts first (0 = all)
)

$ZabbixUrl = "http://10.10.5.54/api_jsonrpc.php"
# API token is kept outside the repo: $env:ZABBIX_API_TOKEN, or %USERPROFILE%\.cabi-secrets\zabbix-token.txt
$Token = $env:ZABBIX_API_TOKEN
if (-not $Token) {
    $tokenFile = Join-Path $env:USERPROFILE '.cabi-secrets\zabbix-token.txt'
    if (Test-Path -LiteralPath $tokenFile) { $Token = (Get-Content -LiteralPath $tokenFile -Raw).Trim() }
}
if (-not $Token) { throw "No Zabbix API token. Set `$env:ZABBIX_API_TOKEN or create $env:USERPROFILE\.cabi-secrets\zabbix-token.txt" }

$OldTemplate = "Windows by Zabbix agent active"
$NewTemplate = "Windows by Zabbix agent"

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

# --- Look up both templates ---
function Get-Tpl($name) {
    $t = Invoke-Zbx "template.get" @{ filter = @{ host = @($name) }; output = @("templateid","host") }
    if (-not $t) { throw "Template not found: $name" }
    $t[0]
}
$old = Get-Tpl $OldTemplate
$new = Get-Tpl $NewTemplate
Write-Host "Old template id: $($old.templateid)   New template id: $($new.templateid)"

# --- Find hosts linked to the old template ---
$hostsFound = Invoke-Zbx "host.get" @{
    templateids         = @($old.templateid)
    output              = @("hostid","host","name")
    selectParentTemplates = @("templateid","host")
}
Write-Host "Hosts linked to '$OldTemplate': $($hostsFound.Count)"

if ($Limit -gt 0) { $hostsFound = $hostsFound | Select-Object -First $Limit }

$ok = 0; $failed = 0
foreach ($h in $hostsFound) {
    try {
        # Keep every other linked template, add the new one
        $keep = @($h.parentTemplates | Where-Object { $_.templateid -ne $old.templateid } |
                  ForEach-Object { @{ templateid = $_.templateid } })
        if (-not ($keep | Where-Object { $_.templateid -eq $new.templateid })) {
            $keep += @{ templateid = $new.templateid }
        }

        if ($DryRun) {
            Write-Host "DRYRUN: $($h.name)  keeps: $((($h.parentTemplates | Where-Object { $_.templateid -ne $old.templateid }).host) -join ', ')  + $NewTemplate"
            continue
        }

        Invoke-Zbx "host.update" @{
            hostid          = $h.hostid
            templates_clear = @(@{ templateid = $old.templateid })
            templates       = $keep
        } | Out-Null

        Write-Host "UPDATED: $($h.name)"; $ok++
    }
    catch {
        Write-Warning "FAILED: $($h.name) - $($_.Exception.Message)"; $failed++
    }
}

Write-Host "`nDone. Updated: $ok  Failed: $failed"