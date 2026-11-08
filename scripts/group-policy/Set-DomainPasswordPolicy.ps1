#Requires -Version 5.1
#Requires -Modules ActiveDirectory, GroupPolicy
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Sets the domain password and account lockout policy in the Default Domain Policy GPO.

.DESCRIPTION
    Writes the [System Access] section of the Default Domain Policy (GptTmpl.inf in SYSVOL on the
    PDC emulator) and bumps the GPO version so domain controllers apply the change.

    The policy is set in the GPO rather than with Set-ADDefaultDomainPasswordPolicy because domain
    controllers re-apply the Default Domain Policy on every security refresh, which reverts any
    direct change to the domain object.

    Idempotent: compares the GPO's current values with the desired ones and only writes when they
    differ. Supports -WhatIf. Logs to C:\Logs\ and backs up GptTmpl.inf there before changing it.

.EXAMPLE
    .\Set-DomainPasswordPolicy.ps1 -WhatIf -Verbose
    Shows what would change without writing anything.

.EXAMPLE
    .\Set-DomainPasswordPolicy.ps1 -Verbose
    gpupdate /target:computer /force
    Get-ADDefaultDomainPasswordPolicy
    Applies the policy, refreshes it on the DC, and confirms the live values.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(0, 14)]    [int]$MinPasswordLength               = 12,
    [ValidateRange(0, 999)]   [int]$MaxPasswordAgeDays              = 365,
    [ValidateRange(0, 998)]   [int]$MinPasswordAgeDays              = 1,
    [ValidateRange(0, 24)]    [int]$PasswordHistoryCount            = 24,
                              [bool]$ComplexityEnabled              = $true,
    [ValidateRange(0, 999)]   [int]$LockoutThreshold                = 5,
    [ValidateRange(0, 99999)] [int]$LockoutDurationMinutes          = 15,
    [ValidateRange(1, 99999)] [int]$LockoutObservationWindowMinutes = 15,
    [string]$LogPath = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('Set-DomainPasswordPolicy_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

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
    # --- Validate combinations AD would reject -------------------------------------------------
    if ($MaxPasswordAgeDays -ne 0 -and $MinPasswordAgeDays -ge $MaxPasswordAgeDays) {
        throw "MinPasswordAgeDays ($MinPasswordAgeDays) must be less than MaxPasswordAgeDays ($MaxPasswordAgeDays)."
    }
    if ($LockoutDurationMinutes -ne 0 -and $LockoutObservationWindowMinutes -gt $LockoutDurationMinutes) {
        throw "LockoutObservationWindowMinutes ($LockoutObservationWindowMinutes) cannot exceed LockoutDurationMinutes ($LockoutDurationMinutes)."
    }

    # --- Desired [System Access] values (GptTmpl.inf key names and units) ----------------------
    $desired = [ordered]@{
        MinimumPasswordAge    = $MinPasswordAgeDays
        MaximumPasswordAge    = $MaxPasswordAgeDays
        MinimumPasswordLength = $MinPasswordLength
        PasswordComplexity    = [int]$ComplexityEnabled
        PasswordHistorySize   = $PasswordHistoryCount
        LockoutBadCount       = $LockoutThreshold
        ResetLockoutCount     = $LockoutObservationWindowMinutes
        LockoutDuration       = $LockoutDurationMinutes
    }
    if ($LockoutThreshold -eq 0) {
        # With lockout disabled, the duration and reset settings are not defined.
        $desired.Remove('ResetLockoutCount')
        $desired.Remove('LockoutDuration')
    }

    # --- Locate the Default Domain Policy ------------------------------------------------------
    $domain  = Get-ADDomain
    $ddpGuid = '31B2F340-016D-11D2-945F-00C04FB984F9'
    $null    = Get-GPO -Guid $ddpGuid -Domain $domain.DNSRoot   # fails loudly if missing
    $pdc     = $domain.PDCEmulator
    $gpoRoot = "\\$pdc\SYSVOL\$($domain.DNSRoot)\Policies\{$ddpGuid}"
    $infPath = Join-Path $gpoRoot 'Machine\Microsoft\Windows NT\SecEdit\GptTmpl.inf'
    $gptIni  = Join-Path $gpoRoot 'GPT.INI'
    $gpoDn   = "CN={$ddpGuid},CN=Policies,CN=System,$($domain.DistinguishedName)"

    Write-Log "Domain: $($domain.DNSRoot); PDC emulator: $pdc"
    Write-Log "GptTmpl.inf: $infPath"

    if (-not (Test-Path $infPath)) { throw "GptTmpl.inf not found at $infPath" }

    # --- Read GptTmpl.inf (UTF-16 LE) and find [System Access] ---------------------------------
    $lines = [System.Collections.Generic.List[string]]@(Get-Content -Path $infPath -Encoding Unicode)

    $sectionStart = -1
    $sectionEnd   = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $trimmed = $lines[$i].Trim()
        if ($trimmed -eq '[System Access]') { $sectionStart = $i; continue }
        if ($sectionStart -ge 0 -and $trimmed -match '^\[.+\]$') { $sectionEnd = $i; break }
    }
    if ($sectionStart -lt 0) {
        Write-Log '[System Access] section not found; it will be added.' -Level WARN
        $lines.Add('[System Access]')
        $sectionStart = $lines.Count - 1
        $sectionEnd   = $lines.Count
    }

    $current = @{}
    for ($i = $sectionStart + 1; $i -lt $sectionEnd; $i++) {
        if ($lines[$i] -match '^\s*(\w+)\s*=\s*(.*?)\s*$') {
            $current[$Matches[1]] = @{ Index = $i; Value = $Matches[2] }
        }
    }

    # --- Compare ---------------------------------------------------------------------------------
    $results = foreach ($key in $desired.Keys) {
        $cur = if ($current.ContainsKey($key)) { $current[$key].Value } else { $null }
        [pscustomobject]@{
            Setting      = $key
            Current      = $cur
            Desired      = [string]$desired[$key]
            InCompliance = ($cur -eq [string]$desired[$key])
        }
    }
    $changes = @($results | Where-Object { -not $_.InCompliance })

    # --- Apply -----------------------------------------------------------------------------------
    if ($changes.Count -eq 0) {
        Write-Log 'Default Domain Policy already matches the desired settings. No changes made.'
    }
    elseif ($PSCmdlet.ShouldProcess("Default Domain Policy ($($domain.DNSRoot))", "Set $($changes.Count) password/lockout setting(s)")) {
        $backup = Join-Path $LogPath ('GptTmpl_{0:yyyyMMdd_HHmmss}.inf.bak' -f (Get-Date))
        Copy-Item -Path $infPath -Destination $backup
        Write-Log "Backed up GptTmpl.inf to $backup"

        foreach ($c in $changes) {
            $newLine = "$($c.Setting) = $($c.Desired)"
            if ($current.ContainsKey($c.Setting)) {
                $lines[$current[$c.Setting].Index] = $newLine
            }
            else {
                $lines.Insert($sectionEnd, $newLine)
                $sectionEnd++
            }
            Write-Log "$($c.Setting): '$($c.Current)' -> '$($c.Desired)'"
        }
        Set-Content -Path $infPath -Value $lines -Encoding Unicode

        # Bump the computer portion of the GPO version (low 16 bits) in AD and GPT.INI so DCs re-apply it.
        $adGpo      = Get-ADObject -Identity $gpoDn -Properties versionNumber -Server $pdc
        $newVersion = [int]$adGpo.versionNumber + 1
        Set-ADObject -Identity $gpoDn -Replace @{ versionNumber = $newVersion } -Server $pdc

        $gpt = Get-Content -Path $gptIni -Encoding Ascii
        $gpt = $gpt -replace '^(Version=)\d+$', "`${1}$newVersion"
        Set-Content -Path $gptIni -Value $gpt -Encoding Ascii

        Write-Log "GPO version bumped to $newVersion (AD and GPT.INI)."
        Write-Log 'Run gpupdate /target:computer /force on the DC, then Get-ADDefaultDomainPasswordPolicy to confirm.'
    }

    foreach ($r in $results) {
        Write-Log ('{0,-22} current={1,-6} desired={2,-6} ok={3}' -f $r.Setting, $r.Current, $r.Desired, $r.InCompliance)
    }
    Write-Log "Log: $script:logFile"
    $results
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
