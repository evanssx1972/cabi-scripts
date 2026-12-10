# ================================
# CONFIGURATION
# ================================

$Servers = @{
    "RDS"       = @("HQ-RDG1","UK-RDS1")
    "Exchange"  = @("HQ-EX001","HQ-EX1")
    "IIS"       = @("HQ-AS1","HQ-WUG1","HQ-EMS1","HQ-VEEAM-EM01")
}

$AllServers = $Servers.Values | ForEach-Object { $_ } | Sort-Object -Unique

$PfxPath = "\\fileshare\certs\wc_cabi_org_dec2026.pfx"
$PfxPassword = ConvertTo-SecureString "YourPFXPassword" -AsPlainText -Force
$LogFile = "C:\Temp\CertDeploy_$(Get-Date -Format yyyyMMdd_HHmm).log"

# ================================
# LOGGING FUNCTION
# ================================

function Write-Log {
    param($Message)
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "$timestamp - $Message" | Tee-Object -FilePath $LogFile -Append
}

Write-Log "===== STARTING CERTIFICATE DEPLOYMENT ====="

# ================================
# DEPLOYMENT
# ================================

Invoke-Command -ComputerName $AllServers -ScriptBlock {

    param($PfxPath, $PfxPassword)

    function Log { param($msg) Write-Output $msg }

    try {
        Log "---- Processing $env:COMPUTERNAME ----"

        # Import certificate
        $cert = Import-PfxCertificate `
            -FilePath $PfxPath `
            -CertStoreLocation Cert:\LocalMachine\My `
            -Password $PfxPassword `
            -Exportable

        if (!$cert) {
            throw "Certificate import failed"
        }

        $thumbprint = $cert.Thumbprint
        Log "Imported cert with thumbprint $thumbprint"

        # ================================
        # RDS CONFIG
        # ================================
        if (Get-WindowsFeature -Name RDS-RD-Server -ErrorAction SilentlyContinue) {

            Import-Module RemoteDesktop -ErrorAction SilentlyContinue

            try {
                Set-RDCertificate -Role RDGateway -Thumbprint $thumbprint -Force -ErrorAction SilentlyContinue
                Set-RDCertificate -Role RDWebAccess -Thumbprint $thumbprint -Force -ErrorAction SilentlyContinue
                Set-RDCertificate -Role RDRedirector -Thumbprint $thumbprint -Force -ErrorAction SilentlyContinue
                Set-RDCertificate -Role RDPublishing -Thumbprint $thumbprint -Force -ErrorAction SilentlyContinue

                Log "RDS roles updated"
            }
            catch {
                Log "RDS config skipped or failed: $_"
            }
        }

        # ================================
        # EXCHANGE CONFIG
