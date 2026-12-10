
<# =====================================================================
 AKS Savings Plan Calculator (Windows PowerShell 5.1 Compatible)
 - Live PAYG & Savings Plan pricing via the Azure Retail Prices API
 - Optional auto-detect from aks_committed_spend_inventory.json
 - Safe for Windows PowerShell 5.1 (no ?? operator, TLS 1.2 forced)
 - Exports CSV & JSON used in business case
 
 ===================================================================== #>

[CmdletBinding()]
param(
    [string]$VmSize = "Standard_DC4ds_v3",
    [string]$Region = "uksouth",
    [int]$BaselineNodes = 3,
    [string]$InventoryJson = "./aks_committed_spend_inventory.json",
    [int]$HoursPerDay = 24,
    [int]$DaysPerYear = 365,
    [int[]]$CoveragePercents = @(100,75,66,50),
    [int]$TimeoutSec = 60,
    [int]$MaxPages = 5,
    [int]$MaxRetries = 3,
    [int]$RetryDelaySec = 2,
    [string]$OutCsv = ("aks_savingsplan_calculator_{0:yyyyMMdd_HHmmss}.csv" -f (Get-Date)),
    [string]$OutJson = ("aks_savingsplan_calculator_{0:yyyyMMdd_HHmmss}.json" -f (Get-Date))
)

Write-Host "=== AKS Savings Plan Calculator ===" -ForegroundColor Cyan

# --- Force TLS 1.2 for Windows PowerShell 5.1 ---
if ($PSVersionTable.PSVersion.Major -lt 6) {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Write-Host "TLS 1.2 enabled." -ForegroundColor DarkGray
    } catch {
        Write-Warning "Failed to force TLS 1.2; continuing anyway"
    }
}

# ---------------------------------------------------------------------
# JSON auto-detection helpers (Windows PS5-safe)
# ---------------------------------------------------------------------
function Get-AksInventoryFromJson {
    param([string]$Path)

    if (-not (Test-Path $Path)) { return $null }

    try {
        $j = Get-Content -Raw -Path $Path | ConvertFrom-Json -Depth 100
    } catch {
        return $null
    }

    if (-not $j.nodeStatus.items) { return $null }

    $nodes = $j.nodeStatus.items

    # --- Detect VM sizes (PS5-compatible, no null-ops) ---
    $vmLabels = @()
    foreach ($n in $nodes) {
        $vm = $null
        if ($n.metadata.labels.'node.kubernetes.io/instance-type') {
            $vm = $n.metadata.labels.'node.kubernetes.io/instance-type'
        } elseif ($n.metadata.labels.'beta.kubernetes.io/instance-type') {
            $vm = $n.metadata.labels.'beta.kubernetes.io/instance-type'
        }
        if ($vm) { $vmLabels += $vm }
    }
    $vmLabels = $vmLabels | Sort-Object -Unique

    # --- Detect Region ---
    $regions = @()
    foreach ($n in $nodes) {
        $reg = $null
        if ($n.metadata.labels.'topology.kubernetes.io/region') {
            $reg = $n.metadata.labels.'topology.kubernetes.io/region'
        } elseif ($n.metadata.labels.'failure-domain.beta.kubernetes.io/region') {
            $reg = $n.metadata.labels.'failure-domain.beta.kubernetes.io/region'
        }
        if ($reg) { $regions += $reg }
    }
    $regions = $regions | Sort-Object -Unique

    # --- Count ready nodes ---
    $readyCount = 0
    foreach ($n in $nodes) {
        $ready = $false
        foreach ($c in $n.status.conditions) {
            if ($c.type -eq "Ready" -and $c.status -eq "True") {
                $ready = $true
            }
        }
        if ($ready) { $readyCount++ }
    }
    if ($readyCount -eq 0) { $readyCount = $nodes.Count }

    [PSCustomObject]@{
        VmSizes = $vmLabels
        Regions = $regions
        NodeCount = $readyCount
    }
}

# ---------------------------------------------------------------------
# Retry wrapper
# ---------------------------------------------------------------------
function Invoke-WithRetry {
    param([scriptblock]$Script)

    $attempt = 0
    while ($attempt -lt $MaxRetries) {
        try {
            return & $Script
        } catch {
            $attempt++
            if ($attempt -ge $MaxRetries) {
                throw
            }
            Start-Sleep -Seconds $RetryDelaySec
        }
    }
}

# ---------------------------------------------------------------------
# Azure Retail Prices API query (paged)
# ---------------------------------------------------------------------

function Get-RetailPricesForSku {
    param(
        [string]$VmSize,
        [string]$Region
    )

    $baseUrl = "https://prices.azure.com/api/retail/prices"

    # --- Build OData filter (NOT URL-encoded yet) ---
    $filter = "armRegionName eq '$Region' and skuName eq '$VmSize'"

    # --- Encode using HttpUtility (more reliable for PS 5.1) ---
    Add-Type -AssemblyName System.Web
    $encodedFilter = [System.Web.HttpUtility]::UrlEncode($filter)

    # --- SAFE concatenation to avoid $filter interpolation bugs ---
    $url = $baseUrl + "?`$filter=" + $encodedFilter

    $items = @()
    $page = 0

    do {
        $page++
        $resp = Invoke-WithRetry { Invoke-RestMethod -Uri $url -TimeoutSec $TimeoutSec -Method GET }

        if ($resp.Items) { 
            $items += $resp.Items 
        }

        # --- Protect against malformed NextPageLink ---
        if ($resp.NextPageLink -and $resp.NextPageLink.StartsWith("http")) {
            $url = $resp.NextPageLink
        } else {
            $url = $null
        }

        if ($page -ge $MaxPages) {
            Write-Warning "Reached MaxPages=$MaxPages; stopping pagination"
            break
        }

    } while ($url)

    $payg = $items | Where-Object { $_.type -eq "Consumption" -and $_.skuName -eq $VmSize }
    $sp1  = $items | Where-Object { $_.type -eq "SavingsPlan" -and $_.term -eq "1 Year"  -and $_.skuName -eq $VmSize }
    $sp3  = $items | Where-Object { $_.type -eq "SavingsPlan" -and $_.term -eq "3 Year"  -and $_.skuName -eq $VmSize }

    [PSCustomObject]@{
        Payg = $payg
        Sp1  = $sp1
        Sp3  = $sp3
    }
}

# ---------------------------------------------------------------------
# Select representative price row
# ---------------------------------------------------------------------
function Select-UnitPrice {
    param([array]$items)
    if (-not $items -or $items.Count -eq 0) { return $null }

    $sorted = $items | Sort-Object -Property @{Expression="effectiveStartDate";Descending=$true}
    return $sorted[0]
}

# ---------------------------------------------------------------------
# JSON auto-detection
# ---------------------------------------------------------------------
$auto = Get-AksInventoryFromJson -Path $InventoryJson
if ($auto) {
    if ($auto.VmSizes.Count -gt 1) { Write-Warning "Multiple VM sizes; using $($auto.VmSizes[0])" }
    if ($auto.Regions.Count -gt 1) { Write-Warning "Multiple regions; using $($auto.Regions[0])" }

    if ($auto.VmSizes.Count -ge 1 -and $auto.VmSizes[0]) {
        $VmSize = $auto.VmSizes[0]
    }
    if ($auto.Regions.Count -ge 1 -and $auto.Regions[0]) {
        $Region = $auto.Regions[0].ToLower()
    }
    if ($auto.NodeCount -gt 0) {
        $BaselineNodes = $auto.NodeCount
    }

    Write-Host "Auto‑detected: VM=$VmSize Region=$Region Nodes=$BaselineNodes" -ForegroundColor Yellow
} else {
    Write-Host "Using manual inputs..." -ForegroundColor Yellow
}

# ---------------------------------------------------------------------
# Query pricing
# ---------------------------------------------------------------------
Write-Host "Querying Azure Retail API..." -ForegroundColor Cyan

try {
    $pricing = Get-RetailPricesForSku -VmSize $VmSize -Region $Region
} catch {
    Write-Error "Retail API request failed: $($_.Exception.Message)"
    exit 1
}

$paygItem = Select-UnitPrice $pricing.Payg
$sp1Item  = Select-UnitPrice $pricing.Sp1
$sp3Item  = Select-UnitPrice $pricing.Sp3

if (-not $paygItem) {
    Write-Error "No PAYG price returned for $VmSize/$Region"
    exit 1
}

$currency = $paygItem.currencyCode
$annualHours = $HoursPerDay * $DaysPerYear

Write-Host "PAYG/hour:  $($paygItem.unitPrice) $currency" -ForegroundColor Green
