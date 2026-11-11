#Requires -Version 5.1
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Compares the live lab domain against the committed reference snapshot (reference-snapshot/).

.DESCRIPTION
    Rebuilds each snapshot CSV in memory with the same queries used to capture the reference:
      ous.csv, users.csv, groups.csv, default-password-policy.csv, fgpp.csv
    then compares them line by line with the files in -ReferencePath.

    Reports MATCH or DIFF per file and logs every differing row (reference-only / current-only).
    Read-only unless -ExportPath is given, in which case it also writes a fresh snapshot there
    (supports -WhatIf). Logs to C:\Logs\.

.EXAMPLE
    .\Test-LabAgainstSnapshot.ps1 -Verbose
    Compare the domain with the repo's reference-snapshot folder.

.EXAMPLE
    .\Test-LabAgainstSnapshot.ps1 -ExportPath C:\Lab\new-snapshot
    Compare, and also save the current state as a new snapshot.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ReferencePath = (Join-Path $PSScriptRoot '..\..\reference-snapshot'),
    [string]$RootOUName    = 'HomeLab',
    [string]$ExportPath,
    [string]$LogPath       = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('Test-LabAgainstSnapshot_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Add-Content -Path $script:logFile -Value $line -WhatIf:$false
    Write-Verbose $line
}

function Get-LabSnapshot {
    param([Parameter(Mandatory)][string]$Base)

    # Keep these pipelines identical to the ones that produced reference-snapshot/,
    # or every comparison will report formatting differences.
    $snap = [ordered]@{}

    $snap['ous.csv'] = Get-ADOrganizationalUnit -Filter * -SearchBase $Base |
        Select-Object Name, DistinguishedName | Sort-Object DistinguishedName |
        ConvertTo-Csv -NoTypeInformation

    $snap['users.csv'] = Get-ADUser -Filter * -SearchBase $Base -Properties Department, Title |
        Select-Object SamAccountName, Name, Department, Title, Enabled, DistinguishedName | Sort-Object SamAccountName |
        ConvertTo-Csv -NoTypeInformation

    $snap['groups.csv'] = Get-ADGroup -Filter * -SearchBase $Base -Properties Members |
        Select-Object Name, GroupScope, GroupCategory,
            @{ n = 'Members'; e = { ($_.Members | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' } | Sort-Object) -join ';' } } |
        Sort-Object Name |
        ConvertTo-Csv -NoTypeInformation

    $snap['default-password-policy.csv'] = Get-ADDefaultDomainPasswordPolicy |
        Select-Object MinPasswordLength, MaxPasswordAge, MinPasswordAge, PasswordHistoryCount, ComplexityEnabled,
                      LockoutThreshold, LockoutDuration, LockoutObservationWindow |
        ConvertTo-Csv -NoTypeInformation

    $snap['fgpp.csv'] = Get-ADFineGrainedPasswordPolicy -Filter * |
        Select-Object Name, Precedence, MinPasswordLength, MaxPasswordAge, MinPasswordAge, PasswordHistoryCount,
                      ComplexityEnabled, LockoutThreshold, LockoutDuration,
            @{ n = 'AppliesTo'; e = { ($_.AppliesTo | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' }) -join ';' } } |
        ConvertTo-Csv -NoTypeInformation

    $snap
}

try {
    $domain = Get-ADDomain
    $base   = "OU=$RootOUName,$($domain.DistinguishedName)"
    $ReferencePath = (Resolve-Path $ReferencePath).Path

    Write-Log "Domain: $($domain.DNSRoot); search base: $base"
    Write-Log "Reference snapshot: $ReferencePath"

    $current = Get-LabSnapshot -Base $base

    # --- Compare -------------------------------------------------------------------------------
    $results = foreach ($file in $current.Keys) {
        $refFile = Join-Path $ReferencePath $file
        $cur     = @($current[$file])

        if (-not (Test-Path $refFile)) {
            Write-Log "$file has no reference file." -Level WARN
            [pscustomobject]@{ File = $file; Status = 'NO REFERENCE'; RefRows = 0; CurrentRows = [math]::Max($cur.Count - 1, 0); Differences = $null }
            continue
        }

        $ref = @(Get-Content -Path $refFile | Where-Object { $_ -ne '' })

        if ($ref.Count -eq 0 -or $cur.Count -eq 0) {
            $diff = @()
            if ($ref.Count -ne $cur.Count) { $diff = @($ref | ForEach-Object { [pscustomobject]@{ SideIndicator = '<='; InputObject = $_ } }) + @($cur | ForEach-Object { [pscustomobject]@{ SideIndicator = '=>'; InputObject = $_ } }) }
        }
        else {
            $diff = @(Compare-Object -ReferenceObject $ref -DifferenceObject $cur)
        }

        foreach ($d in $diff) {
            $side = if ($d.SideIndicator -eq '<=') { 'reference only' } else { 'current only  ' }
            Write-Log "$file | $side | $($d.InputObject)" -Level WARN
        }

        [pscustomobject]@{
            File        = $file
            Status      = $(if ($diff.Count -eq 0) { 'MATCH' } else { 'DIFF' })
            RefRows     = [math]::Max($ref.Count - 1, 0)
            CurrentRows = [math]::Max($cur.Count - 1, 0)
            Differences = $diff.Count
        }
    }

    foreach ($r in $results) {
        Write-Log ('{0,-28} {1,-12} ref={2,-3} current={3,-3} diffs={4}' -f $r.File, $r.Status, $r.RefRows, $r.CurrentRows, $r.Differences)
    }

    # --- Optional export -----------------------------------------------------------------------
    if ($ExportPath -and $PSCmdlet.ShouldProcess($ExportPath, 'Write current snapshot')) {
        if (-not (Test-Path $ExportPath)) { New-Item -ItemType Directory -Path $ExportPath -Force | Out-Null }
        foreach ($file in $current.Keys) {
            Set-Content -Path (Join-Path $ExportPath $file) -Value $current[$file] -Encoding Ascii
        }
        Write-Log "Current snapshot written to $ExportPath"
    }

    $matched = @($results | Where-Object Status -eq 'MATCH').Count
    Write-Log "$matched of $(@($results).Count) files match the reference. Log: $script:logFile"
    $results
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
