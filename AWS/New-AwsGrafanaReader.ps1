<#
  Creates the read-only IAM user 'grafana-readonly' in the Dev Team account (677276073923) for the Grafana AWS collector.
  Programmatic access only (no console password), inline policy = Describe/List on EC2, EBS snapshots, DLM, Recycle Bin, CloudWatch,
  and only from CABI's external IPs. Run from C:\scripts\AWS after:  aws sso login --sso-session cabi
  Prints the access key ONCE - paste it into ~/.config/cabi/aws.env on kubernetes-master-01 (commands are printed at the end).
#>
$ErrorActionPreference = 'Stop'
$p = @('--profile','cabi-audit-677276073923')
$user = 'grafana-readonly'
$exists = aws iam get-user --user-name $user @p 2>$null
if (-not $exists) { aws iam create-user --user-name $user --tags Key=Purpose,Value=Grafana-monitoring Key=Owner,Value=IT-Infrastructure @p | Out-Null; "Created IAM user $user" }
aws iam put-user-policy --user-name $user --policy-name GrafanaReadOnly --policy-document file://aws-grafana-readonly-policy.json @p
"Policy GrafanaReadOnly attached"
$keys = (aws iam list-access-keys --user-name $user @p | ConvertFrom-Json).AccessKeyMetadata
if ($keys.Count -ge 1) { "An access key already exists for $user ($($keys.AccessKeyId -join ', ')). Delete it first if you need a new one:"; "  aws iam delete-access-key --user-name $user --access-key-id <id> --profile cabi-audit-677276073923"; return }
$k = (aws iam create-access-key --user-name $user @p | ConvertFrom-Json).AccessKey
""
"=== Access key (shown once - do not save it on this PC) ==="
"AWS_ACCESS_KEY_ID=$($k.AccessKeyId)"
"AWS_SECRET_ACCESS_KEY=$($k.SecretAccessKey)"
""
"On kubernetes-master-01 run the commands below and paste the two values when asked."
