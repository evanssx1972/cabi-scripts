
# PowerShell Script: AD Toolkit Menu
# Description: Interactive menu-driven Active Directory management toolkit

function Show-Menu {
    Clear-Host
    Write-Host "==============================="
    Write-Host " Active Directory Toolkit Menu"
    Write-Host "==============================="
    Write-Host "1. List Inactive Users"
    Write-Host "2. Export Group Memberships"
    Write-Host "3. Disable Stale Computers"
    Write-Host "4. List Locked-Out Users"
    Write-Host "5. Export All AD Users"
    Write-Host "6. Check AD Replication"
    Write-Host "7. List Service Accounts"
    Write-Host "8. Audit Privileged Group Changes"
    Write-Host "9. Generate Summary Report"
    Write-Host "10. Check Password Expiration"
    Write-Host "11. Clean Up Disabled Accounts"
    Write-Host "12. Send Results via Email"
    Write-Host "13. Exit"
    Write-Host "==============================="
}

function List-InactiveUsers {
    Get-ADUser -Filter {Enabled -eq $true -and LastLogonDate -lt (Get-Date).AddDays(-90)} -Properties LastLogonDate |
    Select Name, SamAccountName, LastLogonDate |
    Export-Csv "InactiveUsers.csv" -NoTypeInformation
    Write-Host "Inactive users exported to InactiveUsers.csv"
    Pause
}

function Export-GroupMemberships {
    $group = Read-Host "Enter group name"
    Get-ADGroupMember -Identity $group |
    Select Name, SamAccountName |
    Export-Csv "$group-Members.csv" -NoTypeInformation
    Write-Host "Group members exported to $group-Members.csv"
    Pause
}

function Disable-StaleComputers {
    Get-ADComputer -Filter {LastLogonDate -lt (Get-Date).AddDays(-90)} -Properties LastLogonDate |
    Disable-ADAccount
    Write-Host "Stale computer accounts disabled."
    Pause
}

function List-LockedOutUsers {
    Search-ADAccount -LockedOut |
    Select Name, SamAccountName |
    Export-Csv "LockedOutUsers.csv" -NoTypeInformation
    Write-Host "Locked-out users exported to LockedOutUsers.csv"
    Pause
}

function Export-AllADUsers {
    Get-ADUser -Filter * -Properties DisplayName, EmailAddress, Enabled |
    Select DisplayName, EmailAddress, Enabled |
    Export-Csv "AllADUsers.csv" -NoTypeInformation
    Write-Host "All AD users exported to AllADUsers.csv"
    Pause
}

function Check-ADReplication {
    repadmin /replsummary
    Pause
}

function List-ServiceAccounts {
    Get-ADUser -Filter {Name -like "*svc*"} |
    Select Name, SamAccountName, Enabled |
    Export-Csv "ServiceAccounts.csv" -NoTypeInformation
    Write-Host "Service accounts exported to ServiceAccounts.csv"
    Pause
}

function Audit-PrivilegedGroups {
    $groups = @("Domain Admins", "Enterprise Admins")
    foreach ($group in $groups) {
        Get-ADGroupMember -Identity $group |
        Select Name, SamAccountName |
        Export-Csv "$group-Audit.csv" -NoTypeInformation
        Write-Host "$group membership exported to $group-Audit.csv"
    }
    Pause
}

function Generate-SummaryReport {
    $report = @()
    $report += "AD Summary Report - $(Get-Date)"
    $report += "Inactive Users: " + (Get-ADUser -Filter {Enabled -eq $true -and LastLogonDate -lt (Get-Date).AddDays(-90)}).Count
    $report += "Locked-Out Users: " + (Search-ADAccount -LockedOut).Count
    $report += "Disabled Computers: " + (Get-ADComputer -Filter {Enabled -eq $false}).Count
    $report | Out-File "AD_Summary_Report.txt"
    Write-Host "Summary report saved to AD_Summary_Report.txt"
    Pause
}

function Check-PasswordExpiration {
    Get-ADUser -Filter * -Properties "msDS-UserPasswordExpiryTimeComputed" |
    Select-Object Name, @{Name="PasswordExpiry";Expression={[datetime]::FromFileTime(
# PowerShell Script: AD Toolkit Menu
# Description: Interactive menu-driven Active Directory management toolkit

function Show-Menu {
    Clear-Host
    Write-Host "==============================="
    Write-Host " Active Directory Toolkit Menu"
    Write-Host "==============================="
    Write-Host "1. List Inactive Users"
    Write-Host "2. Export Group Memberships"
    Write-Host "3. Disable Stale Computers"
    Write-Host "4. List Locked-Out Users"
    Write-Host "5. Export All AD Users"
    Write-Host "6. Check AD Replication"
    Write-Host "7. List Service Accounts"
    Write-Host "8. Exit"
    Write-Host "==============================="
}

function List-InactiveUsers {
    Get-ADUser -Filter {Enabled -eq $true -and LastLogonDate -lt (Get-Date).AddDays(-90)} -Properties LastLogonDate |
    Select Name, SamAccountName, LastLogonDate |
    Export-Csv "InactiveUsers.csv" -NoTypeInformation
    Write-Host "Inactive users exported to InactiveUsers.csv"
    Pause
}

function Export-GroupMemberships {
    $group = Read-Host "Enter group name"
    Get-ADGroupMember -Identity $group |
    Select Name, SamAccountName |
    Export-Csv "$group-Members.csv" -NoTypeInformation
    Write-Host "Group members exported to $group-Members.csv"
    Pause
}

function Disable-StaleComputers {
    Get-ADComputer -Filter {LastLogonDate -lt (Get-Date).AddDays(-90)} -Properties LastLogonDate |
    Disable-ADAccount
    Write-Host "Stale computer accounts disabled."
    Pause
}

function List-LockedOutUsers {
    Search-ADAccount -LockedOut |
    Select Name, SamAccountName |
    Export-Csv "LockedOutUsers.csv" -NoTypeInformation
    Write-Host "Locked-out users exported to LockedOutUsers.csv"
    Pause
}

function Export-AllADUsers {
    Get-ADUser -Filter * -Properties DisplayName, EmailAddress, Enabled |
    Select DisplayName, EmailAddress, Enabled |
    Export-Csv "AllADUsers.csv" -NoTypeInformation
    Write-Host "All AD users exported to AllADUsers.csv"
    Pause
}

function Check-ADReplication {
    repadmin /replsummary
    Pause
}

function List-ServiceAccounts {
    Get-ADUser -Filter {Name -like "*svc*"} |
    Select Name, SamAccountName, Enabled |
    Export-Csv "ServiceAccounts.csv" -NoTypeInformation
    Write-Host "Service accounts exported to ServiceAccounts.csv"
    Pause
}

# Main loop
Do {
    Show-Menu
    $choice = Read-Host "Select an option (1-8)"
    Switch ($choice) {
        "1" { List-InactiveUsers }
        "2" { Export-GroupMemberships }
        "3" { Disable-StaleComputers }
        "4" { List-LockedOutUsers }
        "5" { Export-AllADUsers }
        "6" { Check-ADReplication }
        "7" { List-ServiceAccounts }
        "8" { Write-Host "Exiting..."; break }
        Default { Write-Host "Invalid selection. Please try again."; Pause }
    }
} While ($true)
."msDS-UserPasswordExpiryTimeComputed")}} |
    Export-Csv "PasswordExpiryReport.csv" -NoTypeInformation
    Write-Host "Password expiration report saved to PasswordExpiryReport.csv"
    Pause
}

function Cleanup-DisabledAccounts {
    Get-ADUser -Filter {Enabled -eq $false} |
    Remove-ADObject -Confirm:$false
    Write-Host "Disabled user accounts removed."
    Pause
}

function Send-EmailReport {
    $smtpServer = "mail.cabi.org"
    $from = "adhealth@cabi.org"
    $to = "s.evans@cabi.org"
    $subject = "AD Toolkit Report - $(Get-Date -Format 'yyyy-MM-dd')"
    $body = Get-Content "AD_Summary_Report.txt" | Out-String
    Send-MailMessage -From $from -To $to -Subject $subject -Body $body -SmtpServer $smtpServer
    Write-Host "Email sent to $to"
    Pause
}

# Main loop
Do {
    Show-Menu
    $choice = Read-Host "Select an option (1-13)"
    Switch ($choice) {
        "1" { List-InactiveUsers }
        "2" { Export-GroupMemberships }
        "3" { Disable-StaleComputers }
        "4" { List-LockedOutUsers }
        "5" { Export-AllADUsers }
        "6" { Check-ADReplication }
        "7" { List-ServiceAccounts }
        "8" { Audit-PrivilegedGroups }
        "9" { Generate-SummaryReport }
        "10" { Check-PasswordExpiration }
        "11" { Cleanup-DisabledAccounts }
        "12" { Send-EmailReport }
        "13" { Write-Host "Exiting..."; break }
        Default { Write-Host "Invalid selection. Please try again."; Pause }
    }
} While ($true)
