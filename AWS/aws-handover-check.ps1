#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only "handover" check of the CABI AWS estate after Ankit's departure.

.DESCRIPTION
    Answers the questions the configuration audit could not:
      1. Root users        - root emails, root MFA, centralised root management, recent root sign-ins (with IP)
      2. Account contacts  - primary + billing / operations / security alternate contacts per account
      3. Alert recipients  - every SNS email/SMS subscription (incl. Control Tower security notifications)
      4. Billing alerts    - budgets + who they notify, cost anomaly alerts, billing alarms
      5. Support plan      - Basic vs paid, per account
      6. Workloads         - API Gateway APIs + custom domains, Route 53 zones, certificates, resource tags (owners),
                             EC2 key pairs, CloudFormation stacks, Secrets Manager secrets
      7. Ankit's footprint - everything he changed in the last 90 days (CloudTrail), plus anywhere 'kaushik' appears

    Makes NO changes. Uses the cabi-audit-<accountId> profiles created by aws-audit.ps1 - run that once first.

    Things no API exposes (the script reminds you at the end):
      - the Entra -> AWS SCIM provisioning token expiry date
      - the payment method on the account
      - whose phone / device holds each root MFA

.EXAMPLE
    .\aws-handover-check.ps1

.EXAMPLE
    .\aws-handover-check.ps1 -Regions eu-west-2,ap-south-1,ap-southeast-1,us-east-1 -LeaverPattern 'kaushik|ankit'
#>
[CmdletBinding()]
param(
    [string]   $SsoSession        = 'cabi',
    [string]   $ManagementProfile = 'cabi-mgmt',
    [string]   $LeaverUserName    = 'a.kaushik@cabi.org',
    [string]   $LeaverPattern     = 'kaushik|ankit',   # regex
    # eu-west-2 = home, ap-south-1 / ap-southeast-1 = where workloads were found, us-east-1 = global services (IAM, billing, root sign-in)
    [string[]] $Regions = @('eu-west-2', 'ap-south-1', 'ap-southeast-1', 'us-east-1'),
    [string]   $OutDir = (Join-Path (Get-Location) ('aws-handover-' + (Get-Date -Format 'yyyyMMdd-HHmm')))
)

$ErrorActionPreference = 'Continue'
$env:AWS_PAGER = ''
$mp = $ManagementProfile
$script:Problems = New-Object System.Collections.Generic.List[object]
$script:Flags    = New-Object System.Collections.Generic.List[object]

# ---------------------------------------------------------------- helpers
function Invoke-Aws {
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string[]] $Cmd,
        [string] $AwsProfile,
        [string] $Region,
        [switch] $Quiet
    )
    $all = @($Cmd) + @('--output', 'json')
    if ($AwsProfile) { $all += @('--profile', $AwsProfile) }
    if ($Region)     { $all += @('--region',  $Region) }
    $errFile = [System.IO.Path]::GetTempFileName()
    $out  = & aws @all 2> $errFile
    $code = $LASTEXITCODE
    $err  = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
    Remove-Item $errFile -ErrorAction SilentlyContinue
    if ($code -ne 0) {
        $msg = ("$err").Trim()
        $script:LastError = $msg
        $script:Problems.Add([pscustomobject]@{ Profile = $AwsProfile; Region = $Region; Command = ($Cmd -join ' '); Error = $msg })
        if (-not $Quiet) { Write-Warning ("aws {0} [{1} {2}] failed: {3}" -f ($Cmd -join ' '), $AwsProfile, $Region, $msg) }
        return $null
    }
    $script:LastError = ''
    $text = ($out | Out-String).Trim()
    if (-not $text) { return $null }
    return ($text | ConvertFrom-Json)
}
function Get-OutPath([string] $RelPath) {
    $path = Join-Path $OutDir $RelPath
    $dir  = Split-Path $path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return $path
}
function Save-Csv($Rows, [string] $RelPath) {
    $p = Get-OutPath $RelPath
    $items = @(foreach ($x in $Rows) { if ($null -ne $x) { $x } })
    if ($items.Count -gt 0) { $items | Export-Csv -Path $p -NoTypeInformation -Encoding UTF8 }
    else { Set-Content -Path $p -Value '(none found)' -Encoding UTF8 }
}
function NewList { return ,(New-Object System.Collections.Generic.List[object]) }
function Flag([string] $Area, [string] $Message) {
    $script:Flags.Add([pscustomobject]@{ Area = $Area; Finding = $Message })
    Write-Host "  ! $Message" -ForegroundColor Yellow
}
function TagString($Tags) {
    return ((@($Tags) | Where-Object { $_ } | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')
}

# ---------------------------------------------------------------- pre-flight
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) { throw 'AWS CLI v2 not found.' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Write-Host "Output folder: $OutDir" -ForegroundColor Cyan

$me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp -Quiet
if (-not $me) {
    Write-Host 'Session expired - a browser window will open to sign in...' -ForegroundColor Yellow
    & aws sso login --sso-session $SsoSession
    $me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp
    if (-not $me) { throw "Cannot authenticate with profile '$mp'." }
}
Write-Host "Signed in as $($me.Arn)" -ForegroundColor Green

$accounts = @((Invoke-Aws @('organizations', 'list-accounts') -AwsProfile $mp).Accounts | Where-Object { $_ })
$profiles = @(& aws configure list-profiles 2>$null)
$targets = NewList
foreach ($a in $accounts) {
    $pn = "cabi-audit-$($a.Id)"
    if ($a.Id -eq $me.Account -and ($profiles -notcontains $pn)) { $pn = $mp }
    if ($profiles -notcontains $pn -and $pn -ne $mp) { Write-Warning "No profile $pn for $($a.Name) - run aws-audit.ps1 once to create it. Skipping."; continue }
    $targets.Add([pscustomobject]@{ Name = $a.Name; Id = $a.Id; Email = $a.Email; Profile = $pn })
}
Write-Host ("Accounts: {0}" -f (($targets | ForEach-Object { $_.Name }) -join ', '))

# ---------------------------------------------------------------- 1. Root users
Write-Host "`n== 1. Root users ==" -ForegroundColor Cyan
$orgFeatures = Invoke-Aws @('iam', 'list-organizations-features') -AwsProfile $mp -Quiet
$centralRoot = @($orgFeatures.EnabledFeatures)
if ($centralRoot -contains 'RootCredentialsManagement') { Write-Host '  Centralised root credential management: ON' }
else { Flag 'Root' 'Centralised root access management is OFF - each member account still has its own root password.' }

$rootRows = NewList; $rootLogins = NewList
foreach ($t in $targets) {
    $sum = (Invoke-Aws @('iam', 'get-account-summary') -AwsProfile $t.Profile).SummaryMap
    $vmfa = @((Invoke-Aws @('iam', 'list-virtual-mfa-devices') -AwsProfile $t.Profile).VirtualMFADevices | Where-Object { $_ -and ($_.SerialNumber -like '*root-account-mfa-device*' -or "$($_.User.Arn)" -like '*:root') })
    $mfaType = if ($sum.AccountMFAEnabled -eq 1) { if ($vmfa.Count) { "Virtual (authenticator app), enabled $($vmfa[0].EnableDate)" } else { 'Hardware key / passkey' } } else { 'NONE' }
    $rootRows.Add([pscustomobject]@{ Account = $t.Name; AccountId = $t.Id; RootEmail = $t.Email; RootMFA = $mfaType; RootAccessKeys = $sum.AccountAccessKeysPresent })
    if ($mfaType -eq 'NONE') { Flag 'Root' "$($t.Name): root user has no MFA (root email $($t.Email))." }

    foreach ($r in $Regions) {
        $ev = (Invoke-Aws @('cloudtrail', 'lookup-events', '--lookup-attributes', 'AttributeKey=Username,AttributeValue=root', '--max-items', '200') -AwsProfile $t.Profile -Region $r -Quiet).Events
        foreach ($e in @($ev)) { if ($e) {
            $d = $null; try { $d = $e.CloudTrailEvent | ConvertFrom-Json } catch {}
            $rootLogins.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Time = $e.EventTime; Event = $e.EventName; SourceIP = $d.sourceIPAddress; Result = $d.responseElements.ConsoleLogin; UserAgent = $d.userAgent })
        } }
    }
}
Save-Csv $rootRows 'summary/01-root-users.csv'
Save-Csv ($rootLogins | Sort-Object Time -Descending) 'summary/02-root-activity-last-90-days.csv'
$rl = @($rootLogins | Where-Object { $_.Event -eq 'ConsoleLogin' })
if ($rl.Count) { foreach ($x in ($rl | Sort-Object Time -Descending | Select-Object -First 5)) { Write-Host ("  Root sign-in: {0} {1} from {2} ({3})" -f $x.Account, $x.Time, $x.SourceIP, $x.Result) } }

# ---------------------------------------------------------------- 2. Account contacts
Write-Host "`n== 2. Account contacts ==" -ForegroundColor Cyan
$contactRows = NewList
foreach ($t in $targets) {
    $ci = (Invoke-Aws @('account', 'get-contact-information') -AwsProfile $t.Profile -Quiet).ContactInformation
    $contactRows.Add([pscustomobject]@{ Account = $t.Name; Type = 'PRIMARY'; Name = $ci.FullName; Title = $ci.CompanyName; Email = ''; Phone = $ci.PhoneNumber })
    foreach ($type in @('BILLING', 'OPERATIONS', 'SECURITY')) {
        $c = (Invoke-Aws @('account', 'get-alternate-contact', '--alternate-contact-type', $type) -AwsProfile $t.Profile -Quiet).AlternateContact
        if ($c) { $contactRows.Add([pscustomobject]@{ Account = $t.Name; Type = $type; Name = $c.Name; Title = $c.Title; Email = $c.EmailAddress; Phone = $c.PhoneNumber }) }
        else {
            $contactRows.Add([pscustomobject]@{ Account = $t.Name; Type = $type; Name = '(not set)'; Title = ''; Email = ''; Phone = '' })
            if ($type -eq 'SECURITY') { Flag 'Contacts' "$($t.Name): no SECURITY contact - AWS security notices only go to the root email." }
        }
    }
}
Save-Csv $contactRows 'summary/03-account-contacts.csv'

# ---------------------------------------------------------------- 3. Alert recipients (SNS)
Write-Host "`n== 3. Who receives alerts (SNS subscriptions) ==" -ForegroundColor Cyan
$subRows = NewList
foreach ($t in $targets) { foreach ($r in $Regions) {
    $subs = (Invoke-Aws @('sns', 'list-subscriptions') -AwsProfile $t.Profile -Region $r -Quiet).Subscriptions
    foreach ($s in @($subs)) { if ($s) {
        $subRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Topic = ($s.TopicArn -split ':')[-1]; Protocol = $s.Protocol; Endpoint = $s.Endpoint; Status = $(if ($s.SubscriptionArn -eq 'PendingConfirmation') { 'Pending confirmation' } else { 'Confirmed' }) })
    } }
} }
Save-Csv $subRows 'summary/04-alert-subscriptions.csv'
$ctSubs = @($subRows | Where-Object { $_.Topic -like 'aws-controltower-*' -and $_.Protocol -in @('email', 'email-json', 'sms') })
if ($ctSubs.Count -eq 0) { Flag 'Alerts' 'Nobody (email/SMS) is subscribed to the Control Tower notification topics.' }
else { foreach ($x in $ctSubs) { Write-Host ("  {0} -> {1} ({2})" -f $x.Topic, $x.Endpoint, $x.Status) } }

# ---------------------------------------------------------------- 4. Billing alerts
Write-Host "`n== 4. Budgets and billing alerts ==" -ForegroundColor Cyan
$budgetRows = NewList
foreach ($t in $targets) {
    $budgets = (Invoke-Aws @('budgets', 'describe-budgets', '--account-id', $t.Id) -AwsProfile $t.Profile -Region 'us-east-1' -Quiet).Budgets
    foreach ($b in @($budgets)) { if ($b) {
        $notes = (Invoke-Aws @('budgets', 'describe-notifications-for-budget', '--account-id', $t.Id, '--budget-name', $b.BudgetName) -AwsProfile $t.Profile -Region 'us-east-1' -Quiet).Notifications
        $who = @()
        foreach ($n in @($notes)) { if ($n) {
            $nArg = "NotificationType=$($n.NotificationType),ComparisonOperator=$($n.ComparisonOperator),Threshold=$($n.Threshold),ThresholdType=$($n.ThresholdType)"
            $subs = (Invoke-Aws @('budgets', 'describe-subscribers-for-notification', '--account-id', $t.Id, '--budget-name', $b.BudgetName, '--notification', $nArg) -AwsProfile $t.Profile -Region 'us-east-1' -Quiet).Subscribers
            foreach ($s in @($subs)) { if ($s) { $who += "$($n.Threshold)% $($n.NotificationType): $($s.Address)" } }
        } }
        $budgetRows.Add([pscustomobject]@{ Account = $t.Name; Budget = $b.BudgetName; Type = $b.BudgetType; Limit = "$($b.BudgetLimit.Amount) $($b.BudgetLimit.Unit)"; TimeUnit = $b.TimeUnit; ActualSpend = "$($b.CalculatedSpend.ActualSpend.Amount)"; Notifies = ($who -join ' | ') })
    } }
}
Save-Csv $budgetRows 'summary/05-budgets.csv'
if ($budgetRows.Count -eq 0) { Flag 'Billing' 'No AWS Budgets exist in any account.' }

$anomRows = NewList
$anom = (Invoke-Aws @('ce', 'get-anomaly-subscriptions') -AwsProfile $mp -Region 'us-east-1' -Quiet).AnomalySubscriptions
foreach ($s in @($anom)) { if ($s) {
    $anomRows.Add([pscustomobject]@{ Name = $s.SubscriptionName; Frequency = $s.Frequency; Subscribers = ((@($s.Subscribers) | ForEach-Object { "$($_.Type):$($_.Address)" }) -join '; ') })
} }
Save-Csv $anomRows 'summary/06-cost-anomaly-alerts.csv'
if ($anomRows.Count -eq 0) { Flag 'Billing' 'No Cost Anomaly Detection alert subscriptions.' }

$alarmRows = NewList
foreach ($t in $targets) {
    $al = (Invoke-Aws @('cloudwatch', 'describe-alarms') -AwsProfile $t.Profile -Region 'us-east-1' -Quiet).MetricAlarms
    foreach ($a in @($al)) { if ($a -and $a.Namespace -eq 'AWS/Billing') {
        $alarmRows.Add([pscustomobject]@{ Account = $t.Name; Alarm = $a.AlarmName; Threshold = $a.Threshold; State = $a.StateValue; Actions = ($a.AlarmActions -join '; ') })
    } }
}
Save-Csv $alarmRows 'summary/07-billing-alarms.csv'

# ---------------------------------------------------------------- 5. Support plan
Write-Host "`n== 5. Support plan ==" -ForegroundColor Cyan
$supportRows = NewList
foreach ($t in $targets) {
    $sev = Invoke-Aws @('support', 'describe-severity-levels') -AwsProfile $t.Profile -Region 'us-east-1' -Quiet
    $plan = if ($sev) { 'Paid (Developer / Business / Enterprise)' } elseif ($script:LastError -match 'SubscriptionRequired') { 'Basic (free) - no technical support cases' } else { "Unknown: $($script:LastError)" }
    $supportRows.Add([pscustomobject]@{ Account = $t.Name; SupportPlan = $plan })
    Write-Host ("  {0,-18} {1}" -f $t.Name, $plan)
}
Save-Csv $supportRows 'summary/08-support-plan.csv'

# ---------------------------------------------------------------- 6. Workloads: APIs, DNS, certs, tags, stacks, secrets, keys
Write-Host "`n== 6. Workloads and ownership clues ==" -ForegroundColor Cyan
$apiRows = NewList; $domRows = NewList; $zoneRows = NewList; $certRows = NewList
$tagRows = NewList; $stackRows = NewList; $secretRows = NewList; $keyRows = NewList; $ec2Rows = NewList
foreach ($t in $targets) {
    Write-Host "  $($t.Name)..."
    $zones = (Invoke-Aws @('route53', 'list-hosted-zones') -AwsProfile $t.Profile -Quiet).HostedZones
    foreach ($z in @($zones)) { if ($z) { $zoneRows.Add([pscustomobject]@{ Account = $t.Name; Zone = $z.Name; Private = $z.Config.PrivateZone; Records = $z.ResourceRecordSetCount; Comment = $z.Config.Comment }) } }

    foreach ($r in $Regions) {
        $rest = (Invoke-Aws @('apigateway', 'get-rest-apis') -AwsProfile $t.Profile -Region $r -Quiet).items
        foreach ($a in @($rest)) { if ($a) {
            $stages = (Invoke-Aws @('apigateway', 'get-stages', '--rest-api-id', $a.id) -AwsProfile $t.Profile -Region $r -Quiet).item
            $apiRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Type = 'REST'; Name = $a.name; Id = $a.id; Created = $a.createdDate; Description = $a.description
                Stages = ((@($stages) | Where-Object { $_ } | ForEach-Object { $_.stageName }) -join '; ')
                Url = ((@($stages) | Where-Object { $_ } | ForEach-Object { "https://$($a.id).execute-api.$r.amazonaws.com/$($_.stageName)" }) -join ' ')
                Tags = (($a.tags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ') })
        } }
        $http = (Invoke-Aws @('apigatewayv2', 'get-apis') -AwsProfile $t.Profile -Region $r -Quiet).Items
        foreach ($a in @($http)) { if ($a) {
            $apiRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Type = $a.ProtocolType; Name = $a.Name; Id = $a.ApiId; Created = $a.CreatedDate; Description = $a.Description; Stages = ''; Url = $a.ApiEndpoint
                Tags = (($a.Tags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ') })
        } }
        $doms = (Invoke-Aws @('apigateway', 'get-domain-names') -AwsProfile $t.Profile -Region $r -Quiet).items
        foreach ($d in @($doms)) { if ($d) {
            $domRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; CustomDomain = $d.domainName; PointDnsTo = $(if ($d.regionalDomainName) { $d.regionalDomainName } else { $d.distributionDomainName }) })
        } }
        $certs = (Invoke-Aws @('acm', 'list-certificates') -AwsProfile $t.Profile -Region $r -Quiet).CertificateSummaryList
        foreach ($c in @($certs)) { if ($c) {
            $certRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Domain = $c.DomainName; Status = $c.Status; Type = $c.Type; Expires = $c.NotAfter; RenewalEligible = $c.RenewalEligibility; InUse = $c.InUse })
        } }
        $res = (Invoke-Aws @('resourcegroupstaggingapi', 'get-resources') -AwsProfile $t.Profile -Region $r -Quiet).ResourceTagMappingList
        foreach ($x in @($res)) { if ($x -and @($x.Tags).Count) {
            $tagRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Resource = $x.ResourceARN; Tags = (TagString $x.Tags) })
        } }
        $stacks = (Invoke-Aws @('cloudformation', 'list-stacks', '--stack-status-filter', 'CREATE_COMPLETE', 'UPDATE_COMPLETE', 'UPDATE_ROLLBACK_COMPLETE', 'ROLLBACK_COMPLETE', 'IMPORT_COMPLETE') -AwsProfile $t.Profile -Region $r -Quiet).StackSummaries
        foreach ($s in @($stacks)) { if ($s) {
            $stackRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Stack = $s.StackName; Status = $s.StackStatus; Created = $s.CreationTime; Updated = $s.LastUpdatedTime
                ControlTower = [bool]($s.StackName -match 'AWSControlTower|aws-controltower|StackSet-AWSControlTower') })
        } }
        $secrets = (Invoke-Aws @('secretsmanager', 'list-secrets') -AwsProfile $t.Profile -Region $r -Quiet).SecretList
        foreach ($s in @($secrets)) { if ($s) {
            $secretRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Secret = $s.Name; Description = $s.Description; Created = $s.CreatedDate; LastChanged = $s.LastChangedDate; LastAccessed = $s.LastAccessedDate; RotationOn = [bool]$s.RotationEnabled; Tags = (TagString $s.Tags) })
        } }
        $keys = (Invoke-Aws @('ec2', 'describe-key-pairs') -AwsProfile $t.Profile -Region $r -Quiet).KeyPairs
        foreach ($k in @($keys)) { if ($k) { $keyRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; KeyPair = $k.KeyName; Created = $k.CreateTime; Type = $k.KeyType }) } }
        $inst = @((Invoke-Aws @('ec2', 'describe-instances') -AwsProfile $t.Profile -Region $r -Quiet).Reservations | ForEach-Object { $_.Instances })
        foreach ($i in $inst) { if ($i) {
            $ec2Rows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Instance = $i.InstanceId; Name = (@($i.Tags) | Where-Object { $_.Key -eq 'Name' } | Select-Object -First 1).Value
                State = $i.State.Name; Type = $i.InstanceType; KeyPair = $i.KeyName; InstanceRole = $i.IamInstanceProfile.Arn; Tags = (TagString $i.Tags) })
        } }
    }
    # Unattached Elastic IPs (cost leak)
    foreach ($r in $Regions) {
        $eips = (Invoke-Aws @('ec2', 'describe-addresses') -AwsProfile $t.Profile -Region $r -Quiet).Addresses
        foreach ($e in @($eips)) { if ($e -and -not $e.AssociationId) { Flag 'Cost' "$($t.Name) $r`: Elastic IP $($e.PublicIp) is not attached to anything (~`$3.60/month)." } }
    }
}
Save-Csv $apiRows    'summary/09-api-gateway-apis.csv'
Save-Csv $domRows    'summary/10-api-custom-domains.csv'
Save-Csv $zoneRows   'summary/11-route53-zones.csv'
Save-Csv $certRows   'summary/12-certificates.csv'
Save-Csv $tagRows    'summary/13-resource-tags-owners.csv'
Save-Csv $stackRows  'summary/14-cloudformation-stacks.csv'
Save-Csv $secretRows 'summary/15-secrets.csv'
Save-Csv $keyRows    'summary/16-ec2-key-pairs.csv'
Save-Csv $ec2Rows    'summary/17-ec2-instances.csv'
if ($zoneRows.Count -eq 0) { Write-Host '  No Route 53 zones - DNS for docs-aws.cabi.org etc. is hosted outside AWS (check your cabi.org DNS provider).' }
$untagged = @($stackRows | Where-Object { -not $_.ControlTower })
if ($untagged.Count) { Write-Host "  $($untagged.Count) non-Control-Tower CloudFormation stack(s) - infrastructure-as-code exists, see 14-cloudformation-stacks.csv" }

# ---------------------------------------------------------------- 7. Ankit's footprint
Write-Host "`n== 7. $LeaverUserName - activity in the last 90 days ==" -ForegroundColor Cyan
$actRows = NewList
foreach ($t in $targets) { foreach ($r in $Regions) {
    $ev = (Invoke-Aws @('cloudtrail', 'lookup-events', '--lookup-attributes', "AttributeKey=Username,AttributeValue=$LeaverUserName", '--max-items', '2000') -AwsProfile $t.Profile -Region $r -Quiet).Events
    foreach ($e in @($ev)) { if ($e) {
        $d = $null; try { $d = $e.CloudTrailEvent | ConvertFrom-Json } catch {}
        if ($d -and $d.readOnly) { continue }   # keep changes only, not reads
        $actRows.Add([pscustomobject]@{ Account = $t.Name; Region = $r; Time = $e.EventTime; Event = $e.EventName; Service = ($e.EventSource -replace '\.amazonaws\.com$', '')
            Resources = ((@($e.Resources) | Where-Object { $_ } | ForEach-Object { $_.ResourceName }) -join '; '); SourceIP = $d.sourceIPAddress })
    } }
} }
Save-Csv ($actRows | Sort-Object Time -Descending) 'summary/18-leaver-changes-last-90-days.csv'
if ($actRows.Count) {
    $last = $actRows | Sort-Object Time -Descending | Select-Object -First 1
    Write-Host ("  {0} changes found. Most recent: {1} {2} in {3}" -f $actRows.Count, $last.Time, $last.Event, $last.Account)
    $actRows | Group-Object Account, Service | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { Write-Host ("    {0,5}  {1}" -f $_.Count, $_.Name) }
} else { Write-Host '  No changes by this user in the last 90 days (CloudTrail event history).' }

# Anywhere the leaver's name still appears
$hits = NewList
$checkSets = @{ 'Account contacts' = $contactRows; 'Alert subscriptions' = $subRows; 'Budgets' = $budgetRows; 'Cost anomaly alerts' = $anomRows
                'Resource tags' = $tagRows; 'Secrets' = $secretRows; 'EC2 key pairs' = $keyRows; 'EC2 instances' = $ec2Rows; 'API Gateway' = $apiRows }
foreach ($k in $checkSets.Keys) {
    foreach ($row in $checkSets[$k]) {
        $line = ($row.PSObject.Properties | ForEach-Object { "$($_.Value)" }) -join ' '
        if ($line -match $LeaverPattern) { $hits.Add([pscustomobject]@{ Where = $k; Account = $row.Account; Detail = $line }) }
    }
}
Save-Csv $hits 'summary/19-where-leaver-still-appears.csv'
foreach ($h in $hits) { Flag 'Leaver' "'$LeaverPattern' still appears in $($h.Where) ($($h.Account))." }

# ---------------------------------------------------------------- finish
$manual = @(
    [pscustomobject]@{ Area = 'Manual check'; Finding = 'Entra -> AWS sync token expiry: IAM Identity Center console > Settings > Identity source > Automatic provisioning (no API exposes it).' }
    [pscustomobject]@{ Area = 'Manual check'; Finding = 'Payment method and invoice recipient: Billing console > Payment preferences (management account).' }
    [pscustomobject]@{ Area = 'Manual check'; Finding = 'Whose phone/key holds each root MFA: sign in as root on each account and check, or ask the dev team.' }
)
$allFindings = @($script:Flags.ToArray()) + @($manual)
Save-Csv $allFindings 'summary/00-FINDINGS.csv'
Save-Csv $script:Problems 'summary/99-errors.csv'

$zip = "$OutDir.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip

Write-Host "`nDone. $($script:Flags.Count) finding(s) flagged - see summary\00-FINDINGS.csv" -ForegroundColor Green
Write-Host 'Still to check by hand (no API for these):' -ForegroundColor Cyan
foreach ($m in $manual) { Write-Host "  - $($m.Finding)" }
Write-Host "`nZip: $zip" -ForegroundColor Cyan