#Requires -Version 5.1
<#
.SYNOPSIS
    Rebuilds the Juno / Compendium GPU server in the Dev Team AWS account, with backups this time.

.DESCRIPTION
    Recreates the deleted 'LLM' server for Vidhi Shah's Compendium datasheet work:
      - first GPU type with capacity, tried in order across every London zone:
        g6.xlarge (L4 24 GB) -> g5.xlarge (A10G 24 GB) -> g4dn.xlarge (T4 16 GB, last resort)
      - Ubuntu 22.04 Deep Learning image (NVIDIA drivers + CUDA ready)
      - 250 GB encrypted gp3 disk that SURVIVES termination
      - optional Ollama pre-install (Vidhi then pulls her models)
      - SSH allowed only from the CIDRs you list
      - tries to reclaim the old public IP 35.176.54.207 so existing firewall allow-lists (e.g. MarkLogic) keep working
      - termination protection on, IMDSv2 enforced
      - daily snapshots kept 7 days (Data Lifecycle Manager) + a 7-day Recycle Bin rule for deleted snapshots
      - tagged with owner, project and cost code

    Shows the plan and asks before creating anything. Safe to re-run: existing key pair, security group,
    DLM policy and Recycle Bin rule are reused.

.EXAMPLE
    .\aws-rebuild-juno.ps1 -AllowedCidrs '185.17.164.196/32','<other CABI IP>/32' -InstallOllama

.EXAMPLE
    .\aws-rebuild-juno.ps1 -AllowedCidrs '185.17.164.196/32' -InstallOllama -InstanceTypes g6.xlarge,g5.xlarge
#>
[CmdletBinding()]
param(
    [string]   $AwsProfile     = 'cabi-audit-677276073923',     # Dev Team, admin role (created by aws-audit.ps1)
    [string]   $SsoSession     = 'cabi',
    [string]   $Region         = 'eu-west-2',
    [string]   $Name           = 'Juno-Compendium',
    [Alias('InstanceType')]
    [string[]] $InstanceTypes  = @('g6.xlarge', 'g5.xlarge', 'g4dn.xlarge'),   # tried in this order
    [int]      $DiskGb         = 250,
    [Parameter(Mandatory = $true)] [string[]] $AllowedCidrs,  # who may SSH in, e.g. CABI office/VPN public IPs as x.x.x.x/32
    [string]   $ReclaimIp      = '35.176.54.207',
    [string]   $Owner          = 'V.Shah@cabi.org',
    [string]   $CostCode       = 'E1040/51535',
    [string]   $KeyName        = 'juno-compendium-key',
    [switch]   $InstallOllama
)

$ErrorActionPreference = 'Stop'
$env:AWS_PAGER = ''
$p = @('--profile', $AwsProfile, '--region', $Region)
$work = Join-Path (Get-Location) ("juno-rebuild-" + (Get-Date -Format 'yyyyMMdd-HHmm'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function AwsJson {   # run aws, return parsed JSON (or $null on failure when -Soft)
    param([Parameter(Mandatory = $true, Position = 0)] [string[]] $Cmd, [switch] $Soft)
    $errFile = [IO.Path]::GetTempFileName()
    $out = & aws @Cmd @p --output json 2> $errFile
    $code = $LASTEXITCODE; $err = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue); Remove-Item $errFile -ErrorAction SilentlyContinue
    if ($code -ne 0) { if ($Soft) { $script:LastErr = "$err".Trim(); return $null } ; throw "aws $($Cmd -join ' ') failed: $err" }
    $t = ($out | Out-String).Trim(); if (-not $t) { return $null }; return ($t | ConvertFrom-Json)
}
function WriteLf([string] $Path, [string[]] $Lines) { [IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n")) }
function Step([string] $m) { Write-Host "`n== $m" -ForegroundColor Cyan }

# ---------------------------------------------------------------- 0. Sign in
Step 'Checking sign-in'
$me = AwsJson @('sts', 'get-caller-identity') -Soft
if (-not $me) { & aws sso login --sso-session $SsoSession; $me = AwsJson @('sts', 'get-caller-identity') }
$acct = $me.Account
Write-Host "  Account $acct as $($me.Arn)"

# ---------------------------------------------------------------- 1. Work out the plan (read-only)
Step 'Working out the plan'
$ami = (AwsJson @('ssm', 'get-parameter', '--name', '/aws/service/deeplearning/ami/x86_64/base-oss-nvidia-driver-gpu-ubuntu-22.04/latest/ami-id') -Soft).Parameter.Value
if (-not $ami) {
    $imgs = (AwsJson @('ec2', 'describe-images', '--owners', 'amazon', '--filters', 'Name=name,Values=Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 22.04)*', 'Name=state,Values=available')).Images
    $ami = ($imgs | Sort-Object CreationDate -Descending | Select-Object -First 1).ImageId
}
if (-not $ami) { throw 'Could not find the AWS Deep Learning Ubuntu 22.04 image in this region.' }
$img = (AwsJson @('ec2', 'describe-images', '--image-ids', $ami)).Images[0]
Write-Host "  Image   : $($img.Name) ($ami)"

$vpc = ((AwsJson @('ec2', 'describe-vpcs', '--filters', 'Name=isDefault,Values=true')).Vpcs | Select-Object -First 1).VpcId
if (-not $vpc) { throw 'No default VPC in this region.' }
$allSubnets = @((AwsJson @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpc", 'Name=default-for-az,Values=true')).Subnets | Sort-Object AvailabilityZone)
$attempts = New-Object System.Collections.Generic.List[object]
foreach ($t in $InstanceTypes) {
    $azs = @((AwsJson @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone', '--filters', "Name=instance-type,Values=$t")).InstanceTypeOfferings.Location)
    foreach ($sn in $allSubnets) { if ($azs -contains $sn.AvailabilityZone) { $attempts.Add([pscustomobject]@{ Type = $t; Subnet = $sn }) } }
}
if (-not $attempts.Count) { throw "None of $($InstanceTypes -join ', ') is offered in any default subnet of $Region." }
Write-Host "  Network : default VPC $vpc"
Write-Host "  Will try, in order: $(($attempts | ForEach-Object { "$($_.Type)@$($_.Subnet.AvailabilityZone)" }) -join ', ')"

$existing = (AwsJson @('ec2', 'describe-instances', '--filters', "Name=tag:Name,Values=$Name", 'Name=instance-state-name,Values=pending,running,stopping,stopped')).Reservations
if (@($existing).Count) { throw "An instance named '$Name' already exists - stop here to avoid building a second one." }
$oldDisks = @((AwsJson @('ec2', 'describe-volumes', '--filters', "Name=tag:Name,Values=$Name", 'Name=status,Values=available')).Volumes)
foreach ($v in $oldDisks) { Write-Host "  Note: unattached disk from an earlier build: $($v.VolumeId) ($($v.Size) GB, $($v.AvailabilityZone)). It still costs money and is still backed up - delete it if not needed: aws ec2 delete-volume --volume-id $($v.VolumeId) --profile $AwsProfile --region $Region" -ForegroundColor Yellow }

Write-Host ''
Write-Host '  PLAN' -ForegroundColor Yellow
Write-Host "   - First of $($InstanceTypes -join ' > ') with capacity in $Region, $DiskGb GB encrypted gp3 disk (kept if the server is terminated)"
Write-Host "   - SSH (port 22) allowed only from: $($AllowedCidrs -join ', ')"
Write-Host "   - Public IP: try to reclaim $ReclaimIp, otherwise a new Elastic IP"
Write-Host "   - Key pair '$KeyName' (private key saved to $work)"
Write-Host "   - Ollama pre-installed: $([bool]$InstallOllama)"
Write-Host "   - Daily snapshots kept 7 days + 7-day Recycle Bin; termination protection on"
Write-Host "   - Tags: Name=$Name, Project=Juno, Owner=$Owner, CostCode=$CostCode"
$price = @{ 'g5.xlarge' = 1.277; 'g6.xlarge' = 1.0216; 'g6.2xlarge' = 1.24095 }
$rates = ($InstanceTypes | ForEach-Object { if ($price[$_]) { '{0} ${1}/hr' -f $_, $price[$_] } else { "$_ (see price list)" } }) -join ', '
Write-Host ("   - Cost while RUNNING: $rates. Disk $DiskGb GB gp3 = ~`${0:N0}/month even when stopped." -f ($DiskGb * 0.0928)) -ForegroundColor Yellow
if ((Read-Host "`n  Type YES to build") -ne 'YES') { Write-Host 'Cancelled - nothing created.'; return }

$tagList = "{Key=Name,Value=$Name},{Key=Project,Value=Juno},{Key=Owner,Value=$Owner},{Key=CostCode,Value=$CostCode}"

# ---------------------------------------------------------------- 2. Key pair
Step 'Key pair'
$pem = Join-Path $work "$KeyName.pem"
if (AwsJson @('ec2', 'describe-key-pairs', '--key-names', $KeyName) -Soft) {
    Write-Host "  '$KeyName' already exists - reusing it (whoever holds its .pem can log in)."
} else {
    $k = AwsJson @('ec2', 'create-key-pair', '--key-name', $KeyName, '--key-type', 'ed25519', '--tag-specifications', "ResourceType=key-pair,Tags=[$tagList]")
    WriteLf $pem @($k.KeyMaterial.TrimEnd())
    Write-Host "  Private key saved: $pem  (send it to $Owner securely, then delete your copy)" -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 3. Security group
Step 'Security group'
$sgName = "$Name-ssh"
$sg = ((AwsJson @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$vpc", "Name=group-name,Values=$sgName")).SecurityGroups | Select-Object -First 1).GroupId
if (-not $sg) {
    $sg = (AwsJson @('ec2', 'create-security-group', '--group-name', $sgName, '--description', "SSH to $Name from CABI only", '--vpc-id', $vpc, '--tag-specifications', "ResourceType=security-group,Tags=[$tagList]")).GroupId
}
foreach ($c in $AllowedCidrs) {
    $r = AwsJson @('ec2', 'authorize-security-group-ingress', '--group-id', $sg, '--protocol', 'tcp', '--port', '22', '--cidr', $c) -Soft
    if (-not $r -and $script:LastErr -notmatch 'Duplicate') { throw $script:LastErr }
}
Write-Host "  $sg ($sgName): SSH from $($AllowedCidrs -join ', ')"

# ---------------------------------------------------------------- 4. Elastic IP
Step 'Public IP'
$eip = (AwsJson @('ec2', 'describe-addresses', '--filters', "Name=tag:Name,Values=$Name")).Addresses | Where-Object { -not $_.AssociationId } | Select-Object -First 1
if ($eip) { Write-Host "  Reusing the IP allocated on a previous run: $($eip.PublicIp)" -ForegroundColor Green }
else { $eip = AwsJson @('ec2', 'allocate-address', '--domain', 'vpc', '--address', $ReclaimIp, '--tag-specifications', "ResourceType=elastic-ip,Tags=[$tagList]") -Soft
       if ($eip) { Write-Host "  Reclaimed the old IP $ReclaimIp" -ForegroundColor Green } }
if (-not $eip) {
    Write-Host "  Could not reclaim $ReclaimIp ($($script:LastErr -replace '\s+', ' ')). Allocating a new one."
    $eip = AwsJson @('ec2', 'allocate-address', '--domain', 'vpc', '--tag-specifications', "ResourceType=elastic-ip,Tags=[$tagList]")
    Write-Host "  NEW public IP: $($eip.PublicIp) - any firewall that allowed $ReclaimIp (e.g. MarkLogic) must be updated" -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 5. Launch
Step 'Launching the server'
$ud = Join-Path $work 'user-data.sh'
$lines = @('#!/bin/bash', 'set -e', "hostnamectl set-hostname $($Name.ToLower())", 'apt-get update -y', 'apt-get install -y htop tmux git unzip')
if ($InstallOllama) {
    $lines += @('curl -fsSL https://ollama.com/install.sh | sh',
                'mkdir -p /etc/systemd/system/ollama.service.d',
                'printf "[Service]\nEnvironment=OLLAMA_HOST=127.0.0.1:11434\n" > /etc/systemd/system/ollama.service.d/override.conf',
                'systemctl daemon-reload && systemctl enable --now ollama')
}
$lines += 'echo "Juno rebuild bootstrap finished $(date)" > /var/log/juno-bootstrap.done'
WriteLf $ud $lines

$bdm = Join-Path $work 'bdm.json'
WriteLf $bdm @("[{""DeviceName"":""$($img.RootDeviceName)"",""Ebs"":{""VolumeSize"":$DiskGb,""VolumeType"":""gp3"",""Encrypted"":true,""DeleteOnTermination"":false}}]")

$run = $null; $InstanceType = $null
foreach ($a in $attempts) {
    $subnet = $a.Subnet
    Write-Host "  Trying $($a.Type) in $($subnet.AvailabilityZone)..."
    $run = AwsJson @('ec2', 'run-instances', '--image-id', $ami, '--instance-type', $a.Type, '--key-name', $KeyName,
                 '--security-group-ids', $sg, '--subnet-id', $subnet.SubnetId, '--count', '1',
                 '--block-device-mappings', "file://$bdm", '--user-data', "file://$ud",
                 '--metadata-options', 'HttpTokens=required,HttpEndpoint=enabled', '--disable-api-termination',
                 '--tag-specifications', "ResourceType=instance,Tags=[$tagList]", "ResourceType=volume,Tags=[$tagList,{Key=Backup,Value=juno-daily}]") -Soft
    if ($run) { $InstanceType = $a.Type; break }
    if ($script:LastErr -match 'VcpuLimitExceeded') { Write-Host "  $($a.Type) is over the account's GPU vCPU limit - skipping." -ForegroundColor Yellow; continue }
    if ($script:LastErr -notmatch 'InsufficientInstanceCapacity|Unsupported') { throw $script:LastErr }
    Write-Host "  No $($a.Type) capacity in $($subnet.AvailabilityZone) right now - trying the next option." -ForegroundColor Yellow
}
if (-not $run) { throw "AWS has no capacity for $($InstanceTypes -join ', ') in any $Region zone at the moment. Nothing else to undo - re-run later (the key, security group and IP are reused)." }
if ($InstanceType -like 'g4dn*') { Write-Host "  NOTE: fell back to $InstanceType - NVIDIA T4 with 16 GB GPU memory, less than the usual 24 GB. Check Vidhi's models fit." -ForegroundColor Yellow }
$iid = $run.Instances[0].InstanceId
Write-Host "  Instance $iid launching..."
& aws ec2 wait instance-running --instance-ids $iid @p
AwsJson @('ec2', 'associate-address', '--instance-id', $iid, '--allocation-id', $eip.AllocationId) | Out-Null
Write-Host "  Running: $InstanceType in $($subnet.AvailabilityZone), public IP $($eip.PublicIp)" -ForegroundColor Green

# ---------------------------------------------------------------- 6. Backups
Step 'Backups'
$role = "arn:aws:iam::${acct}:role/AWSDataLifecycleManagerDefaultRole"
if (-not (AwsJson @('iam', 'get-role', '--role-name', 'AWSDataLifecycleManagerDefaultRole') -Soft)) { AwsJson @('dlm', 'create-default-role') | Out-Null; Start-Sleep -Seconds 10 }
$hasPolicy = (AwsJson @('dlm', 'get-lifecycle-policies', '--target-tags', 'Backup=juno-daily') -Soft).Policies
if (-not $hasPolicy) {
    $pd = Join-Path $work 'dlm-policy.json'
    WriteLf $pd @('{"PolicyType":"EBS_SNAPSHOT_MANAGEMENT","ResourceTypes":["VOLUME"],"TargetTags":[{"Key":"Backup","Value":"juno-daily"}],"Schedules":[{"Name":"Daily-7","CreateRule":{"Interval":24,"IntervalUnit":"HOURS","Times":["01:00"]},"RetainRule":{"Count":7},"CopyTags":true}]}')
    AwsJson @('dlm', 'create-lifecycle-policy', '--description', 'Juno daily snapshots keep 7', '--state', 'ENABLED', '--execution-role-arn', $role, '--policy-details', "file://$pd") | Out-Null
    Write-Host '  Daily snapshot policy created (01:00 UTC, keep 7)'
} else { Write-Host '  Daily snapshot policy already exists' }
if (-not (AwsJson @('rbin', 'list-rules', '--resource-type', 'EBS_SNAPSHOT')).Rules) {
    AwsJson @('rbin', 'create-rule', '--resource-type', 'EBS_SNAPSHOT', '--retention-period', 'RetentionPeriodValue=7,RetentionPeriodUnit=DAYS', '--description', 'Safety net: deleted snapshots recoverable for 7 days') | Out-Null
    Write-Host '  Recycle Bin rule created (deleted snapshots recoverable for 7 days)'
}

# ---------------------------------------------------------------- 7. Hand-over
Step 'Done'
@"
  Server      : $Name ($iid), $InstanceType, $Region
  Public IP   : $($eip.PublicIp)
  Login       : ssh -i $KeyName.pem ubuntu@$($eip.PublicIp)
  GPU check   : nvidia-smi
  Bootstrap   : finished when /var/log/juno-bootstrap.done exists (allow ~5-10 minutes)
  Ollama      : $(if ($InstallOllama) { 'installed, listening on localhost:11434 only (use an SSH tunnel)' } else { 'not installed' })
  Backups     : daily snapshots kept 7 days; disk kept if the server is terminated
  Work folder : $work
"@ | Write-Host
Write-Host "`nNext: send the .pem to $Owner securely, confirm MarkLogic access from $($eip.PublicIp), and stop the server when idle." -ForegroundColor Yellow
