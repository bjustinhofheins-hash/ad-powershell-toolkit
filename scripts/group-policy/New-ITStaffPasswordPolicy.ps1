#Requires -Version 5.1
#Requires -Modules ActiveDirectory
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Creates or updates the PSO_IT_Staff fine-grained password policy and applies it to GG_IT.

.DESCRIPTION
    IT staff get a stricter policy than the Default Domain Policy:
      16-character minimum, 180-day max age, 1-day min age, history 24, complexity on,
      lockout after 3 bad attempts for 30 minutes (30-minute observation window),
      precedence 10, applied to GG_IT.

    Defaults match the original lab (reference-snapshot/fgpp.csv). The lockout observation
    window was not captured in that export; it defaults to the lockout duration.

    Idempotent: creates the PSO if missing, otherwise updates only settings that differ, and adds
    only missing subjects. Supports -WhatIf. Logs to C:\Logs\.

    Run New-LabOUStructure.ps1 first so GG_IT exists. PSOs apply to users and global security
    groups only.

.EXAMPLE
    .\New-ITStaffPasswordPolicy.ps1 -WhatIf -Verbose

.EXAMPLE
    .\New-ITStaffPasswordPolicy.ps1 -Verbose
    Get-ADUserResultantPasswordPolicy -Identity malvarez
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name = 'PSO_IT_Staff',
    [string[]]$AppliesTo = @('GG_IT'),
    [ValidateRange(1, 2147483647)] [int]$Precedence           = 10,
    [ValidateRange(0, 255)]        [int]$MinPasswordLength    = 16,
                                   [timespan]$MaxPasswordAge  = (New-TimeSpan -Days 180),
                                   [timespan]$MinPasswordAge  = (New-TimeSpan -Days 1),
    [ValidateRange(0, 1024)]       [int]$PasswordHistoryCount = 24,
                                   [bool]$ComplexityEnabled   = $true,
    [ValidateRange(0, 65535)]      [int]$LockoutThreshold     = 3,
                                   [timespan]$LockoutDuration          = (New-TimeSpan -Minutes 30),
                                   [timespan]$LockoutObservationWindow = (New-TimeSpan -Minutes 30),
    [string]$LogPath = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('New-ITStaffPasswordPolicy_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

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
    if ($MaxPasswordAge -ne [timespan]::Zero -and $MinPasswordAge -ge $MaxPasswordAge) {
        throw "MinPasswordAge ($MinPasswordAge) must be less than MaxPasswordAge ($MaxPasswordAge)."
    }
    if ($LockoutDuration -ne [timespan]::Zero -and $LockoutObservationWindow -gt $LockoutDuration) {
        throw "LockoutObservationWindow ($LockoutObservationWindow) cannot exceed LockoutDuration ($LockoutDuration)."
    }

    $desired = [ordered]@{
        Precedence                  = $Precedence
        MinPasswordLength           = $MinPasswordLength
        MaxPasswordAge              = $MaxPasswordAge
        MinPasswordAge              = $MinPasswordAge
        PasswordHistoryCount        = $PasswordHistoryCount
        ComplexityEnabled           = $ComplexityEnabled
        ReversibleEncryptionEnabled = $false
        LockoutThreshold            = $LockoutThreshold
        LockoutDuration             = $LockoutDuration
        LockoutObservationWindow    = $LockoutObservationWindow
    }

    # --- Create or update the PSO --------------------------------------------------------------
    $pso = Get-ADFineGrainedPasswordPolicy -Filter "Name -eq '$Name'"
    if (-not $pso) {
        if ($PSCmdlet.ShouldProcess($Name, 'Create fine-grained password policy')) {
            New-ADFineGrainedPasswordPolicy -Name $Name -ProtectedFromAccidentalDeletion $true @desired
            $pso = Get-ADFineGrainedPasswordPolicy -Identity $Name
            Write-Log "Created $Name."
        }
    }
    else {
        $changes = @{}
        foreach ($key in $desired.Keys) {
            if ($pso.$key -ne $desired[$key]) {
                $changes[$key] = $desired[$key]
                Write-Log "$key differs: '$($pso.$key)' -> '$($desired[$key])'"
            }
        }
        if ($changes.Count -eq 0) {
            Write-Log "$Name already matches the desired settings."
        }
        elseif ($PSCmdlet.ShouldProcess($Name, "Update $($changes.Count) setting(s)")) {
            Set-ADFineGrainedPasswordPolicy -Identity $pso @changes
            Write-Log "Updated $($changes.Count) setting(s) on $Name."
        }
    }

    if (-not $pso) {
        Write-Log "WhatIf: would apply $Name to $($AppliesTo -join ', ')."
        return
    }

    # --- Subjects ------------------------------------------------------------------------------
    $currentSubjects = @(Get-ADFineGrainedPasswordPolicySubject -Identity $pso | Select-Object -ExpandProperty Name)
    foreach ($subject in $AppliesTo) {
        $group = Get-ADGroup -Filter "Name -eq '$subject'"
        if (-not $group) {
            Write-Log "Group '$subject' not found; run New-LabOUStructure.ps1 first. Skipped." -Level WARN
            continue
        }
        if ($group.GroupScope -ne 'Global' -or $group.GroupCategory -ne 'Security') {
            Write-Log "Group '$subject' is $($group.GroupScope)/$($group.GroupCategory); PSOs only apply to global security groups. Skipped." -Level WARN
            continue
        }
        if ($currentSubjects -contains $group.Name) {
            Write-Log "$Name already applies to $subject."
        }
        elseif ($PSCmdlet.ShouldProcess($Name, "Apply to $subject")) {
            Add-ADFineGrainedPasswordPolicySubject -Identity $pso -Subjects $group
            Write-Log "Applied $Name to $subject."
        }
    }

    Write-Log "Log: $script:logFile"
    Get-ADFineGrainedPasswordPolicy -Identity $pso |
        Select-Object Name, Precedence, MinPasswordLength, MaxPasswordAge, LockoutThreshold, LockoutDuration,
                      @{ n = 'AppliesTo'; e = { ($_.AppliesTo | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' }) -join ', ' } }
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
