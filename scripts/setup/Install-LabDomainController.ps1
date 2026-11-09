#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Installs AD DS and promotes this server as the first domain controller of a new forest
    (homelab.local by default).

.DESCRIPTION
    0. Host settings: makes NLA wait for the local DC (so the network profile is
       DomainAuthenticated, not Public, after boot) and enables Remote Desktop.
    1. Preflight: checks the computer name, that the expected static IP is present and DHCP is
       disabled on that adapter, and that the server is not already domain-joined.
    2. Installs AD-Domain-Services, DNS, GPMC and the AD management tools if missing.
    3. Prompts for the DSRM password twice (never stored or logged) unless -DsrmPassword is given.
    4. Runs Test-ADDSForestInstallation, then Install-ADDSForest. The server reboots automatically.

    Idempotent: if this server is already a DC for the target domain it logs that and exits.
    Supports -WhatIf. Logs to C:\Logs\.

    Run it from the VM console or an RDP session: the DSRM prompt needs an interactive window,
    so it will not work through qm guest exec.

.EXAMPLE
    .\Install-LabDomainController.ps1 -WhatIf -Verbose

.EXAMPLE
    .\Install-LabDomainController.ps1 -Verbose
    After the reboot, sign in as HOMELAB\Administrator and check:
        Get-ADDomain | Select-Object DNSRoot, NetBIOSName, DomainMode
        Get-Service NTDS, DNS, Netlogon, ADWS
        dcdiag /q
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$DomainName           = 'homelab.local',
    [string]$NetbiosName          = 'HOMELAB',
    [string]$ExpectedComputerName = 'AD-DC01',
    [string]$ExpectedIPAddress    = '192.168.56.10',
    [ValidateSet('WinThreshold')]
    [string]$ForestMode           = 'WinThreshold',   # Windows Server 2016 level, the highest for Server 2022
    [securestring]$DsrmPassword,
    [string]$LogPath              = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('Install-LabDomainController_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Add-Content -Path $script:logFile -Value $line -WhatIf:$false
    Write-Verbose $line
}

function Test-SecureStringEqual {
    param([securestring]$A, [securestring]$B)
    $pa = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($A)
    $pb = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($B)
    try {
        [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pa) -ceq [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pb)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pa)
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pb)
    }
}

function Set-RegistryDword {
    param([string]$Path, [string]$Name, [int]$Value, [string]$Reason)
    $current = (Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue).$Name
    if ($current -eq $Value) {
        Write-Log "$Reason already set ($Name = $Value)."
    }
    elseif ($PSCmdlet.ShouldProcess("$Path\$Name", "Set to $Value ($Reason)")) {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        New-ItemProperty -Path $Path -Name $Name -PropertyType DWord -Value $Value -Force | Out-Null
        Write-Log "$Reason set ($Name = $Value, was '$current')."
    }
}

try {
    Write-Log "Target forest: $DomainName ($NetbiosName), mode $ForestMode"

    # --- Host settings (applied whether or not already promoted) -------------------------------
    # NLA checks for a domain before AD DS starts on the DC itself, fails, and falls back to the
    # Public firewall profile. This makes it wait for the local DC so the profile is DomainAuthenticated.
    Set-RegistryDword -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters' `
        -Name 'AlwaysExpectDomainController' -Value 1 -Reason 'NLA waits for local DC'

    # Remote Desktop, so the build scripts can be run over RDP (through an SSH tunnel in the lab).
    Set-RegistryDword -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' `
        -Name 'fDenyTSConnections' -Value 0 -Reason 'Remote Desktop enabled'
    $rdpRules = @(Get-NetFirewallRule -DisplayGroup 'Remote Desktop' | Where-Object Enabled -eq 'False')
    if ($rdpRules.Count -eq 0) {
        Write-Log 'Remote Desktop firewall rules already enabled.'
    }
    elseif ($PSCmdlet.ShouldProcess('Remote Desktop firewall rules', 'Enable')) {
        $rdpRules | Enable-NetFirewallRule
        Write-Log "Enabled $($rdpRules.Count) Remote Desktop firewall rule(s)."
    }

    # --- Already promoted? ---------------------------------------------------------------------
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    if ($cs.DomainRole -ge 4) {
        if ($cs.Domain -eq $DomainName) {
            Write-Log "Already a domain controller for $DomainName. Nothing to do."
            return
        }
        throw "This server is already a domain controller for '$($cs.Domain)', not '$DomainName'."
    }
    if ($cs.PartOfDomain) {
        throw "This server is joined to '$($cs.Domain)'. A new forest must be created from a workgroup server."
    }

    # --- Preflight -----------------------------------------------------------------------------
    if ($env:COMPUTERNAME -ne $ExpectedComputerName) {
        throw "Computer name is '$env:COMPUTERNAME', expected '$ExpectedComputerName'. Rename and reboot first."
    }
    $ip = Get-NetIPAddress -AddressFamily IPv4 -IPAddress $ExpectedIPAddress -ErrorAction SilentlyContinue
    if (-not $ip) { throw "No adapter has $ExpectedIPAddress. Configure the static IP first." }
    $ipIf = Get-NetIPInterface -InterfaceIndex $ip.InterfaceIndex -AddressFamily IPv4
    if ($ipIf.Dhcp -eq 'Enabled') { throw "DHCP is enabled on '$($ip.InterfaceAlias)'. A domain controller needs a static address." }
    Write-Log "Preflight OK: $env:COMPUTERNAME, $ExpectedIPAddress on '$($ip.InterfaceAlias)', DHCP disabled."

    # --- Roles and tools -----------------------------------------------------------------------
    $features = 'AD-Domain-Services', 'DNS', 'GPMC', 'RSAT-AD-PowerShell', 'RSAT-ADDS'
    $missing  = @(Get-WindowsFeature -Name $features | Where-Object { -not $_.Installed } | Select-Object -ExpandProperty Name)
    if ($missing.Count -eq 0) {
        Write-Log 'Required features already installed.'
    }
    elseif ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Install features: $($missing -join ', ')")) {
        Write-Log "Installing features: $($missing -join ', ')"
        $result = Install-WindowsFeature -Name $missing -IncludeManagementTools
        if (-not $result.Success) { throw "Feature installation failed (exit code $($result.ExitCode))." }
        Write-Log "Features installed. Restart needed: $($result.RestartNeeded)"
    }

    # --- Promotion -----------------------------------------------------------------------------
    if (-not $PSCmdlet.ShouldProcess($DomainName, "Create new forest and promote $env:COMPUTERNAME (the server reboots)")) {
        Write-Log "WhatIf: would promote $env:COMPUTERNAME as the first DC of $DomainName ($NetbiosName) with DNS, forest/domain mode $ForestMode."
        return
    }

    if (-not $DsrmPassword) {
        $DsrmPassword = Read-Host 'DSRM (Directory Services Restore Mode) password' -AsSecureString
        $confirm      = Read-Host 'Confirm DSRM password' -AsSecureString
        if (-not (Test-SecureStringEqual $DsrmPassword $confirm)) { throw 'The DSRM passwords do not match. Nothing was changed.' }
    }
    if ($DsrmPassword.Length -eq 0) { throw 'The DSRM password cannot be empty.' }
    Write-Log 'DSRM password collected (not logged).'

    Import-Module ADDSDeployment
    $promoParams = @{
        DomainName                    = $DomainName
        DomainNetbiosName             = $NetbiosName
        ForestMode                    = $ForestMode
        DomainMode                    = $ForestMode
        InstallDns                    = $true
        SafeModeAdministratorPassword = $DsrmPassword
        DatabasePath                  = 'C:\Windows\NTDS'
        LogPath                       = 'C:\Windows\NTDS'
        SysvolPath                    = 'C:\Windows\SYSVOL'
        NoRebootOnCompletion          = $false
        Force                         = $true
    }

    Write-Log 'Running prerequisite check (Test-ADDSForestInstallation)...'
    $test = Test-ADDSForestInstallation @promoParams -WarningAction SilentlyContinue
    if ($test.Status -ne 'Success') { throw "Prerequisite check failed: $($test.Message)" }
    Write-Log 'Prerequisite check passed.'

    Write-Log "Promoting $env:COMPUTERNAME. The server will reboot automatically when finished."
    Install-ADDSForest @promoParams -WarningAction SilentlyContinue | Out-Null
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
