#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only hunt for leftover AWS resources that still cost money (e.g. the closed Project Juno VM).

.DESCRIPTION
    Scans every account in the organisation and every enabled region for the things that keep billing
    after a VM is "gone": instances, EBS volumes, snapshots, Elastic IPs, AMIs, NAT gateways and load balancers.
    Flags anything whose name, tags or description match -Pattern (default: juno|llm).
    Also pulls last month's and this month's EC2 / VPC cost by account and usage type, so you can see
    exactly which charge you are paying.

    Makes NO changes. Uses the cabi-audit-<accountId> profiles created by aws-audit.ps1.

.EXAMPLE
    .\aws-find-leftovers.ps1

.EXAMPLE
    .\aws-find-leftovers.ps1 -Pattern 'juno' -Regions eu-west-2,eu-west-1
#>
[CmdletBinding()]
param(
    [string]   $SsoSession        = 'cabi',
    [string]   $ManagementProfile = 'cabi-mgmt',
    [string]   $Pattern           = 'juno|llm',
    [string[]] $Regions,
    [string]   $OutDir = (Join-Path (Get-Location) ('aws-leftovers-' + (Get-Date -Format 'yyyyMMdd-HHmm')))
)

$ErrorActionPreference = 'Continue'
$env:AWS_PAGER = ''
$mp = $ManagementProfile

function Invoke-Aws {
    param([Parameter(Mandatory = $true, Position = 0)] [string[]] $Cmd, [string] $AwsProfile, [string] $Region)
    $all = @($Cmd) + @('--output', 'json')
    if ($AwsProfile) { $all += @('--profile', $AwsProfile) }
    if ($Region)     { $all += @('--region',  $Region) }
    $out = & aws @all 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $text = ($out | Out-String).Trim()
    if (-not $text) { return $null }
    return ($text | ConvertFrom-Json)
}
function NewList { return ,(New-Object System.Collections.Generic.List[object]) }
function TagName($Tags)   { return (@($Tags) | Where-Object { $_ -and $_.Key -eq 'Name' } | Select-Object -First 1).Value }
function TagString($Tags) { return ((@($Tags) | Where-Object { $_ } | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ') }
function Save-Csv($Rows, [string] $Name) {
    $p = Join-Path $OutDir $Name
    $items = @(foreach ($x in $Rows) { if ($null -ne $x) { $x } })
    if ($items.Count) { $items | Export-Csv -Path $p -NoTypeInformation -Encoding UTF8 } else { Set-Content -Path $p -Value '(none found)' }
}

if (-not (Get-Command aws -ErrorAction SilentlyContinue)) { throw 'AWS CLI v2 not found.' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp
if (-not $me) {
    Write-Host 'Session expired - a browser window will open to sign in...' -ForegroundColor Yellow
    & aws sso login --sso-session $SsoSession
    $me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp
    if (-not $me) { throw "Cannot authenticate with profile '$mp'." }
}

$accounts = @((Invoke-Aws @('organizations', 'list-accounts') -AwsProfile $mp).Accounts | Where-Object { $_ })
$profiles = @(& aws configure list-profiles 2>$null)
if (-not $Regions) { $Regions = @((Invoke-Aws @('ec2', 'describe-regions') -AwsProfile $mp -Region 'eu-west-2').Regions.RegionName | Sort-Object) }

# Rough London list prices, USD per month - for ranking only, not a bill
$price = @{ EipIdle = 3.65; GbGp3 = 0.093; GbGp2 = 0.116; GbOther = 0.10; GbSnap = 0.053; Nat = 35.0; Lb = 18.0 }

$rows = NewList
foreach ($a in $accounts) {
    $pn = "cabi-audit-$($a.Id)"
    if ($profiles -notcontains $pn) { if ($a.Id -eq $me.Account) { $pn = $mp } else { Write-Warning "No profile for $($a.Name) - run aws-audit.ps1 once first. Skipping."; continue } }
    Write-Host "== $($a.Name) ($($a.Id))" -ForegroundColor Cyan
    foreach ($r in $Regions) {
        Write-Host "   $r"
        $add = {
            param($Type, $Id, $Name, $State, $Detail, $Created, $Monthly, $Tags, $Extra)
            $text = "$Id $Name $Detail $Tags $Extra"
            $rows.Add([pscustomobject]@{
                Account = $a.Name; AccountId = $a.Id; Region = $r; Type = $Type; Id = $Id; Name = $Name; State = $State
                Detail = $Detail; Created = $Created; EstUsdPerMonth = [math]::Round([double]$Monthly, 2); Tags = $Tags
                Matches = [bool]($text -match $Pattern)
            })
        }

        $inst = @((Invoke-Aws @('ec2', 'describe-instances') -AwsProfile $pn -Region $r).Reservations | ForEach-Object { $_.Instances })
        foreach ($i in $inst) { if ($i -and $i.State.Name -ne 'terminated') {
            & $add 'EC2 instance' $i.InstanceId (TagName $i.Tags) $i.State.Name "$($i.InstanceType); key $($i.KeyName); public IP $($i.PublicIpAddress)" $i.LaunchTime 0 (TagString $i.Tags) ''
        } }

        $vols = @((Invoke-Aws @('ec2', 'describe-volumes') -AwsProfile $pn -Region $r).Volumes)
        foreach ($v in $vols) { if ($v) {
            $gb = switch ($v.VolumeType) { 'gp3' { $price.GbGp3 } 'gp2' { $price.GbGp2 } default { $price.GbOther } }
            $att = (@($v.Attachments) | ForEach-Object { $_.InstanceId }) -join ','
            $state = if ($v.State -eq 'available') { 'UNATTACHED' } else { "attached to $att" }
            & $add 'EBS volume' $v.VolumeId (TagName $v.Tags) $state "$($v.Size) GB $($v.VolumeType); from snapshot $($v.SnapshotId)" $v.CreateTime ($v.Size * $gb) (TagString $v.Tags) ''
        } }

        $snaps = @((Invoke-Aws @('ec2', 'describe-snapshots', '--owner-ids', 'self') -AwsProfile $pn -Region $r).Snapshots)
        foreach ($s in $snaps) { if ($s) {
            & $add 'EBS snapshot' $s.SnapshotId (TagName $s.Tags) $s.State "$($s.VolumeSize) GB (billed on changed blocks, so often less); from volume $($s.VolumeId)" $s.StartTime ($s.VolumeSize * $price.GbSnap) (TagString $s.Tags) $s.Description
        } }

        $eips = @((Invoke-Aws @('ec2', 'describe-addresses') -AwsProfile $pn -Region $r).Addresses)
        foreach ($e in $eips) { if ($e) {
            $state = if ($e.AssociationId) { "attached to $($e.InstanceId)$($e.NetworkInterfaceId)" } else { 'UNATTACHED' }
            & $add 'Elastic IP' $e.AllocationId (TagName $e.Tags) $state $e.PublicIp '' $price.EipIdle (TagString $e.Tags) ''
        } }

        $amis = @((Invoke-Aws @('ec2', 'describe-images', '--owners', 'self') -AwsProfile $pn -Region $r).Images)
        foreach ($m in $amis) { if ($m) {
            $snapIds = (@($m.BlockDeviceMappings) | ForEach-Object { $_.Ebs.SnapshotId } | Where-Object { $_ }) -join ','
            & $add 'AMI (image)' $m.ImageId $m.Name $m.State "keeps snapshots: $snapIds" $m.CreationDate 0 (TagString $m.Tags) $m.Description
        } }

        $nats = @((Invoke-Aws @('ec2', 'describe-nat-gateways') -AwsProfile $pn -Region $r).NatGateways)
        foreach ($n in $nats) { if ($n -and $n.State -notin @('deleted', 'deleting')) {
            & $add 'NAT gateway' $n.NatGatewayId (TagName $n.Tags) $n.State "VPC $($n.VpcId)" $n.CreateTime $price.Nat (TagString $n.Tags) ''
        } }

        $lbs = @((Invoke-Aws @('elbv2', 'describe-load-balancers') -AwsProfile $pn -Region $r).LoadBalancers)
        foreach ($l in $lbs) { if ($l) {
            & $add 'Load balancer' $l.LoadBalancerName $l.LoadBalancerName $l.State.Code "$($l.Type), VPC $($l.VpcId)" $l.CreatedTime $price.Lb '' $l.DNSName
        } }
    }
}

# Instance stopped? Its volumes and public IP still bill - show that plainly
foreach ($row in $rows) {
    if ($row.Type -eq 'EC2 instance' -and $row.State -eq 'stopped') {
        $row.Detail = "$($row.Detail) | STOPPED: no compute charge, but its volumes and any Elastic/public IP still bill"
    }
}

Save-Csv ($rows | Sort-Object EstUsdPerMonth -Descending) 'leftover-resources.csv'

# ---- Cost by account + usage type (what you are actually being charged for)
$filter = Join-Path $OutDir 'ce-filter.json'
'{"Dimensions":{"Key":"SERVICE","Values":["EC2 - Other","Amazon Elastic Compute Cloud - Compute","Amazon Virtual Private Cloud","Elastic Load Balancing"]}}' | Set-Content -Path $filter -Encoding ascii
$first = Get-Date -Day 1
$periods = @(
    @{ Label = $first.AddMonths(-1).ToString('MMM yyyy'); Start = $first.AddMonths(-1).ToString('yyyy-MM-dd'); End = $first.ToString('yyyy-MM-dd') },
    @{ Label = "$($first.ToString('MMM yyyy')) to date"; Start = $first.ToString('yyyy-MM-dd'); End = (Get-Date).AddDays(1).ToString('yyyy-MM-dd') }
)
$acctName = @{}; foreach ($a in $accounts) { $acctName[$a.Id] = $a.Name }
$costRows = NewList
foreach ($pd in $periods) {
    if ($pd.Start -eq $pd.End) { continue }
    $ce = Invoke-Aws @('ce', 'get-cost-and-usage', '--time-period', "Start=$($pd.Start),End=$($pd.End)", '--granularity', 'MONTHLY', '--metrics', 'UnblendedCost',
                       '--filter', "file://$filter", '--group-by', 'Type=DIMENSION,Key=LINKED_ACCOUNT', 'Type=DIMENSION,Key=USAGE_TYPE') -AwsProfile $mp -Region 'us-east-1'
    foreach ($rt in @($ce.ResultsByTime)) { foreach ($g in @($rt.Groups)) { if ($g) {
        $amt = [math]::Round([double]$g.Metrics.UnblendedCost.Amount, 2)
        if ($amt -gt 0) { $costRows.Add([pscustomobject]@{ Period = $pd.Label; Account = $acctName[$g.Keys[0]]; UsageType = $g.Keys[1]; Usd = $amt }) }
    } } }
}
Save-Csv ($costRows | Sort-Object Period, @{ Expression = 'Usd'; Descending = $true }) 'ec2-vpc-cost-by-usage-type.csv'

# ---- Console summary
Write-Host "`n== What you are being charged for (EC2 / VPC) ==" -ForegroundColor Green
$costRows | Sort-Object Period, @{ Expression = 'Usd'; Descending = $true } | Format-Table Period, Account, UsageType, Usd -AutoSize | Out-String -Width 250 | Write-Host

Write-Host "== Resources matching '$Pattern' ==" -ForegroundColor Green
$hit = @($rows | Where-Object Matches)
if ($hit.Count) { $hit | Sort-Object EstUsdPerMonth -Descending | Format-Table Account, Region, Type, Id, Name, State, EstUsdPerMonth -AutoSize | Out-String -Width 250 | Write-Host }
else { Write-Host '  None by name or tag - check the list below by date and account.' }

Write-Host "== Everything else that bills while unused (unattached / stopped / idle) ==" -ForegroundColor Green
$idle = @($rows | Where-Object { -not $_.Matches -and ($_.State -in @('UNATTACHED', 'stopped') -or $_.Type -in @('EBS snapshot', 'AMI (image)', 'NAT gateway', 'Load balancer')) })
if ($idle.Count) { $idle | Sort-Object EstUsdPerMonth -Descending | Format-Table Account, Region, Type, Id, Name, State, Created, EstUsdPerMonth -AutoSize | Out-String -Width 250 | Write-Host }
else { Write-Host '  None.' }

Write-Host "Full list: $(Join-Path $OutDir 'leftover-resources.csv')" -ForegroundColor Cyan
Write-Host 'Nothing has been changed. Send the output back before deleting anything.'