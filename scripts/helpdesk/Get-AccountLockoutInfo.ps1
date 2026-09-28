<#
.SYNOPSIS
    Helpdesk tool: shows locked-out AD accounts and which computer caused each lockout.

.DESCRIPTION
    Answers the three questions a lockout ticket always needs:
      - Is the account actually locked, and since when?
      - Which password policy applies (domain default or a fine-grained PSO)?
      - Which computer sent the bad passwords? (Security Event 4740 on the PDC emulator)

    The PDC emulator is queried because every DC forwards bad-password attempts to it,
    so it's the one place that records every lockout in the domain.

    Use -Unlock to unlock the accounts after reviewing them (supports -WhatIf and -Confirm).

.PARAMETER Identity
    One or more SamAccountNames to check. If omitted, every currently locked account is shown.

.PARAMETER Hours
    How far back to search the Security log for lockout events. Default: 24

.PARAMETER Unlock
    Unlock each locked account after reporting on it.

.PARAMETER LogPath
    Log file location. Default: C:\Logs\Get-AccountLockoutInfo.log

.EXAMPLE
    .\Get-AccountLockoutInfo.ps1

.EXAMPLE
    .\Get-AccountLockoutInfo.ps1 -Identity kosei -Unlock
#>
#Requires -Modules ActiveDirectory
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [string[]]$Identity,

    [ValidateRange(1, 720)]
    [int]$Hours = 24,

    [switch]$Unlock,

    [string]$LogPath = 'C:\Logs\Get-AccountLockoutInfo.log'
)

$ErrorActionPreference = 'Stop'

$logDir = Split-Path $LogPath -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -WhatIf:$false | Out-Null }

function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 's'), $Level, $Message
    Add-Content -Path $LogPath -Value $line -WhatIf:$false
    if ($Level -ne 'INFO') { Write-Host $line -ForegroundColor @{ WARN = 'Yellow'; ERROR = 'Red' }[$Level] }
}

$pdc = (Get-ADDomain).PDCEmulator
$userProps = 'LockedOut', 'LockoutTime', 'BadLogonCount', 'LastBadPasswordAttempt', 'LastLogonDate', 'Enabled', 'Department'

# --- Which accounts to report on ---------------------------------------------
if ($Identity) {
    $users = foreach ($id in $Identity) {
        try { Get-ADUser -Identity $id.Trim() -Properties $userProps -Server $pdc }
        catch { Write-Log "User '$id' not found" 'ERROR' }
    }
}
else {
    $users = Search-ADAccount -LockedOut -UsersOnly -Server $pdc |
        ForEach-Object { Get-ADUser -Identity $_.SamAccountName -Properties $userProps -Server $pdc }
}

if (-not $users) {
    Write-Host 'No locked-out accounts found.' -ForegroundColor Green
    Write-Log 'Run found no locked-out accounts'
    return
}

# --- Pull lockout events once from the PDC emulator ---------------------------
# Event 4740 layout: Properties[0] = locked account, Properties[1] = caller computer
$events = @()
try {
    $events = @(Get-WinEvent -ComputerName $pdc -FilterHashtable @{
        LogName   = 'Security'
        Id        = 4740
        StartTime = (Get-Date).AddHours(-$Hours)
    })
}
catch [System.Exception] {
    if ($_.Exception.Message -notmatch 'No events were found') {
        Write-Log "Could not read Security log on ${pdc}: $($_.Exception.Message)" 'WARN'
    }
}

# --- Report -----------------------------------------------------------------
$report = foreach ($u in $users) {
    $userEvents = @($events | Where-Object { $_.Properties[0].Value -eq $u.SamAccountName })
    $sources    = @($userEvents | ForEach-Object { $_.Properties[1].Value } | Where-Object { $_ } | Sort-Object -Unique)

    $pso = Get-ADUserResultantPasswordPolicy -Identity $u -Server $pdc
    $policyName = if ($pso) { $pso.Name } else { 'Default Domain Policy' }

    $lockedSince = if ($u.LockoutTime -and $u.LockoutTime -gt 0) { [DateTime]::FromFileTime($u.LockoutTime) } else { $null }

    [pscustomobject]@{
        SamAccountName   = $u.SamAccountName
        LockedOut        = $u.LockedOut
        LockedSince      = $lockedSince
        LastBadPassword  = $u.LastBadPasswordAttempt
        BadLogonCount    = $u.BadLogonCount
        LockoutSources   = if ($sources) { $sources -join ', ' } else { '(no 4740 events in window)' }
        LockoutEvents    = $userEvents.Count
        PasswordPolicy   = $policyName
        Enabled          = $u.Enabled
    }

    Write-Log "$($u.SamAccountName): LockedOut=$($u.LockedOut), sources=$($sources -join ',') , events=$($userEvents.Count), policy=$policyName"
}

$report | Format-List

# Repeated lockouts from one machine usually mean a saved/stale credential there
foreach ($r in $report | Where-Object { $_.LockoutEvents -ge 3 }) {
    Write-Log "$($r.SamAccountName) locked out $($r.LockoutEvents) times in $Hours h from $($r.LockoutSources). Check for a stale saved password, mapped drive, or service on that machine." 'WARN'
}

# --- Optional unlock --------------------------------------------------------
if ($Unlock) {
    foreach ($r in $report | Where-Object LockedOut) {
        if ($PSCmdlet.ShouldProcess($r.SamAccountName, 'Unlock account')) {
            Unlock-ADAccount -Identity $r.SamAccountName -Server $pdc
            Write-Host "Unlocked $($r.SamAccountName)" -ForegroundColor Green
            Write-Log "$($r.SamAccountName): unlocked by $env:USERNAME"
        }
    }
}
