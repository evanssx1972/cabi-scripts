
$computers = Get-ADComputer -Filter * -Property Name
foreach ($computer in $computers) {
    try {
        $ping = Test-Connection -ComputerName $computer.Name -Count 1 -Quiet
        if ($ping) {
            $domain = (Get-WmiObject -Class Win32_ComputerSystem -ComputerName $computer.Name).Domain
            if ($domain -ne "cabi.org") {
                Write-Host "$($computer.Name) is not joined to the domain"
            }
        } else {
            Write-Host "$($computer.Name) is offline or unreachable"
        }
    } catch {
        Write-Host "Error connecting to $($computer.Name)"
    }
}
