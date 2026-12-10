<#
  Saves the CA certificate(s) behind a domain controller's LDAPS certificate as a PEM file, for Grafana's LDAP setup.
  Run on any domain-joined Windows PC (no admin rights needed):
    powershell -ExecutionPolicy Bypass -File C:\scripts\Grafana\LDAP\Export-LdapsRootCa.ps1
  Writes C:\scripts\Grafana\LDAP\cabi-root-ca.pem (root CA, plus any intermediate CA, no DC certificate).
#>
param(
  [string]$Server = 'hq-dc001.cabi.org',
  [int]$Port = 636,
  [string]$OutFile = 'C:\scripts\Grafana\LDAP\cabi-root-ca.pem'
)
$ErrorActionPreference = 'Stop'

# 1. Get the DC's LDAPS certificate
$tcp = New-Object Net.Sockets.TcpClient($Server, $Port)
$ssl = New-Object Net.Security.SslStream($tcp.GetStream(), $false, { $true })
$ssl.AuthenticateAsClient($Server)
$leaf = New-Object Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
$ssl.Dispose(); $tcp.Dispose()
Write-Host "DC certificate : $($leaf.Subject)  (expires $($leaf.NotAfter.ToString('dd/MM/yyyy')))"
Write-Host "Issued by      : $($leaf.Issuer)"

# 2. Build the chain from this PC's trusted CA stores (domain PCs get the AD CA by Group Policy)
$chain = New-Object Security.Cryptography.X509Certificates.X509Chain
$chain.ChainPolicy.RevocationMode = 'NoCheck'
$ok = $chain.Build($leaf)
$cas = @($chain.ChainElements | Select-Object -Skip 1 | ForEach-Object { $_.Certificate })
if ($cas.Count -eq 0) {
  throw "The DC certificate is self-signed - there is no CA to export. LDAPS needs a certificate from the AD CA (or set LDAP_CA_FILE empty to skip checking)."
}
if (-not $ok) {
  Write-Warning ("Chain not fully trusted on this PC: " + (($chain.ChainStatus | ForEach-Object { $_.StatusInformation.Trim() }) -join '; '))
}

# 3. Write the CA certificate(s) as PEM (LF line endings, ASCII)
$pem = foreach ($c in $cas) {
  $b64 = [Convert]::ToBase64String($c.RawData) -replace '(.{64})', "`$1`n"
  "-----BEGIN CERTIFICATE-----`n$($b64.TrimEnd("`n"))`n-----END CERTIFICATE-----`n"
  Write-Host ("CA exported    : {0}  (expires {1}, thumbprint {2})" -f $c.Subject, $c.NotAfter.ToString('dd/MM/yyyy'), $c.Thumbprint)
}
New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null
[IO.File]::WriteAllText($OutFile, ($pem -join ''), [Text.Encoding]::ASCII)
Write-Host "Saved          : $OutFile"
Write-Host "Next           : scp `"$OutFile`" its@kubernetes-master-01:~/certs/cabi-root-ca.pem"
