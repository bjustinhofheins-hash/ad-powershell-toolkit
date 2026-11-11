#Requires -Version 5.1
#Requires -Modules ActiveDirectory
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Applies post-promotion domain defaults: the default OU for new computers (redircmp) and the
    PDC emulator's external time source.

.DESCRIPTION
    1. Redirects new domain joins from the built-in CN=Computers container to
       OU=Workstations,OU=Computers,OU=HomeLab (redircmp). GPOs cannot be linked to CN=Computers,
       so machines left there miss any computer policy.
    2. With -MoveExistingComputers, moves computers already sitting in CN=Computers into that OU.
    3. On the PDC emulator only, sets the time source to -NtpServer (the Proxmox host in the lab,
       which runs chrony with 'allow 192.168.56.0/24'), marks it reliable, and resyncs.
       Domain members and other DCs follow the domain hierarchy automatically.

    Idempotent: each step checks current state first and only changes what differs.
    Supports -WhatIf. Logs to C:\Logs\.

    Run after Install-LabDomainController.ps1 and New-LabOUStructure.ps1.

.EXAMPLE
    .\Set-LabDomainDefaults.ps1 -MoveExistingComputers -WhatIf -Verbose

.EXAMPLE
    .\Set-LabDomainDefaults.ps1 -MoveExistingComputers -Verbose
    (Get-ADDomain).ComputersContainer
    w32tm /query /status
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RootOUName        = 'HomeLab',
    [string]$ComputersOUPath   = 'OU=Workstations,OU=Computers',   # relative to OU=<RootOUName>
    [string]$NtpServer         = '192.168.56.1',
    [switch]$MoveExistingComputers,
    [string]$LogPath           = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('Set-LabDomainDefaults_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Add-Content -Path $script:logFile -Value $line -WhatIf:$false
    Write-Verbose $line
}

try {
    $domain   = Get-ADDomain
    $targetOU = "$ComputersOUPath,OU=$RootOUName,$($domain.DistinguishedName)"
    $builtIn  = "CN=Computers,$($domain.DistinguishedName)"
    $null     = Get-ADOrganizationalUnit -Identity $targetOU   # fails loudly if missing
    Write-Log "Domain: $($domain.DNSRoot); target computers OU: $targetOU"

    # --- 1. Default location for new computer accounts (redircmp) ------------------------------
    if ($domain.ComputersContainer -eq $targetOU) {
        Write-Log 'New computers already default to the target OU.'
    }
    elseif ($PSCmdlet.ShouldProcess($domain.DNSRoot, "Redirect new computer accounts to $targetOU")) {
        $out = & redircmp.exe $targetOU 2>&1
        if ($LASTEXITCODE -ne 0) { throw "redircmp failed (exit $LASTEXITCODE): $out" }
        $now = (Get-ADDomain).ComputersContainer
        if ($now -ne $targetOU) { throw "redircmp reported success but ComputersContainer is still $now" }
        Write-Log "New computers now default to $targetOU (was $($domain.ComputersContainer))."
    }

    # --- 2. Move computers already in CN=Computers ---------------------------------------------
    if ($MoveExistingComputers) {
        $stray = @(Get-ADComputer -Filter * -SearchBase $builtIn -SearchScope OneLevel)
        if ($stray.Count -eq 0) {
            Write-Log 'No computer accounts left in CN=Computers.'
        }
        foreach ($c in $stray) {
            if ($PSCmdlet.ShouldProcess($c.Name, "Move to $targetOU")) {
                Move-ADObject -Identity $c.DistinguishedName -TargetPath $targetOU
                Write-Log "Moved $($c.Name) to $targetOU."
            }
        }
    }

    # --- 3. PDC emulator time source -----------------------------------------------------------
    $pdcName = ($domain.PDCEmulator -split '\.')[0]
    if ($pdcName -ne $env:COMPUTERNAME) {
        Write-Log "This server is not the PDC emulator ($($domain.PDCEmulator)); time source left as domain hierarchy." -Level WARN
    }
    else {
        $desiredPeer = "$NtpServer,0x8"
        $params      = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters'
        if ($params.NtpServer -eq $desiredPeer -and $params.Type -eq 'NTP') {
            Write-Log "PDC already syncs from $desiredPeer."
        }
        elseif ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Set PDC time source to $desiredPeer")) {
            & w32tm.exe /config "/manualpeerlist:$desiredPeer" /syncfromflags:manual /reliable:yes /update | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "w32tm /config failed (exit $LASTEXITCODE)." }
            Restart-Service w32time
            Start-Sleep -Seconds 5
            & w32tm.exe /resync /force | Out-Null
            Write-Log "PDC time source set to $desiredPeer (was '$($params.NtpServer)', type '$($params.Type)')."
        }

        $source = (& w32tm.exe /query /source 2>&1 | Out-String).Trim()
        Write-Log "Current time source: $source"
    }

    Write-Log "Log: $script:logFile"
    [pscustomobject]@{
        ComputersContainer = (Get-ADDomain).ComputersContainer
        InBuiltInContainer = @(Get-ADComputer -Filter * -SearchBase $builtIn -SearchScope OneLevel).Count
        TimeSource         = $(if ($pdcName -eq $env:COMPUTERNAME) { (& w32tm.exe /query /source 2>&1 | Out-String).Trim() } else { 'n/a (not PDC)' })
    }
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
