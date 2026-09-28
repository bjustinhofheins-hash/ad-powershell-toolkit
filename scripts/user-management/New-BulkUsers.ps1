<#
.SYNOPSIS
    Provisions AD user accounts in bulk from a CSV file.

.DESCRIPTION
    For each row in the CSV:
      - Generates a unique SamAccountName (first initial + last name, e.g. jsmith,
        with a number appended on collision: jsmith2, jsmith3...)
      - Creates the user in OU=<Department>,OU=Users,OU=<Root>
      - Sets a random 16-character temporary password and forces a change at first logon
      - Adds the user to the GG_<Department> security group
      - Logs every action to a log file

    Users that already exist (same first + last name in the same department OU)
    are skipped, so the script is safe to re-run with the same CSV.

    Supports -WhatIf to preview without creating anything.

    Required CSV columns: FirstName, LastName, Department
    Optional CSV columns: Title

.PARAMETER CsvPath
    Path to the input CSV.

.PARAMETER RootOUName
    Top-level OU created by New-LabOUStructure.ps1. Default: HomeLab

.PARAMETER OutputPath
    Where to write the results CSV (includes temp passwords). Defaults to the
    Desktop of whoever runs it, so credentials stay on the DC and out of the repo.

.PARAMETER LogPath
    Log file location. Default: C:\Logs\New-BulkUsers.log

.EXAMPLE
    .\New-BulkUsers.ps1 -CsvPath .\data\sample-users.csv -WhatIf

.EXAMPLE
    .\New-BulkUsers.ps1 -CsvPath .\data\sample-users.csv
#>
#Requires -Modules ActiveDirectory
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path $_ -PathType Leaf })]
    [string]$CsvPath,

    [string]$RootOUName = 'HomeLab',

    [string]$OutputPath = (Join-Path ([Environment]::GetFolderPath('Desktop')) "new-users-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"),

    [string]$LogPath = 'C:\Logs\New-BulkUsers.log'
)

$ErrorActionPreference = 'Stop'

# --- Setup ------------------------------------------------------------------
$domain    = Get-ADDomain
$usersOU   = "OU=Users,OU=$RootOUName,$($domain.DistinguishedName)"
$upnSuffix = $domain.DNSRoot
$usedNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$rng       = [System.Security.Cryptography.RandomNumberGenerator]::Create()

# Logging always writes, even under -WhatIf, so previews are recorded too
$logDir = Split-Path $LogPath -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -WhatIf:$false | Out-Null }

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $prefix = if ($WhatIfPreference) { '[WHATIF] ' } else { '' }
    $line   = '{0} [{1}] {2}{3}' -f (Get-Date -Format 's'), $Level, $prefix, $Message
    $color  = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
    Write-Host $line -ForegroundColor $color
    Add-Content -Path $LogPath -Value $line -WhatIf:$false
}

function Get-RandomIndex {
    param([int]$Max)
    $bytes = [byte[]]::new(4)
    $rng.GetBytes($bytes)
    [BitConverter]::ToUInt32($bytes, 0) % $Max
}

function New-TempPassword {
    param([int]$Length = 16)
    # Ambiguous characters (0/O, 1/l/I) removed so passwords are easy to read out loud
    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!@#$%^&*-_=+?'
    )
    $all = -join $sets
    # Guarantee one character from each set, fill the rest from all sets
    $chars = foreach ($set in $sets) { $set[(Get-RandomIndex $set.Length)] }
    $chars += 1..($Length - $sets.Count) | ForEach-Object { $all[(Get-RandomIndex $all.Length)] }
    # Shuffle so the guaranteed characters aren't always first
    ($chars | Sort-Object { Get-RandomIndex ([int]::MaxValue) }) -join ''
}

function Get-UniqueSamAccountName {
    param([string]$First, [string]$Last)
    $f = ($First -replace '[^a-zA-Z]', '').ToLower()
    $l = ($Last  -replace '[^a-zA-Z]', '').ToLower()
    $base = $f.Substring(0, 1) + $l
    if ($base.Length -gt 17) { $base = $base.Substring(0, 17) }   # SAM max is 20; leave room for a suffix

    $candidate = $base
    $n = 1
    while ($usedNames.Contains($candidate) -or (Get-ADUser -Filter "SamAccountName -eq '$candidate'")) {
        $n++
        $candidate = "$base$n"
    }
    [void]$usedNames.Add($candidate)
    $candidate
}

# --- Validate input ---------------------------------------------------------
$rows = @(Import-Csv -Path $CsvPath)
if ($rows.Count -eq 0) { throw "CSV '$CsvPath' has no rows." }

$required = 'FirstName', 'LastName', 'Department'
$missing  = $required | Where-Object { $_ -notin $rows[0].PSObject.Properties.Name }
if ($missing) { throw "CSV is missing required column(s): $($missing -join ', ')" }

Write-Log "Starting bulk provisioning: $($rows.Count) row(s) from $CsvPath"

# --- Process rows -----------------------------------------------------------
$results = foreach ($row in $rows) {
    $first = "$($row.FirstName)".Trim()
    $last  = "$($row.LastName)".Trim()
    $dept  = "$($row.Department)".Trim()
    $title = "$($row.Title)".Trim()

    if (-not $first -or -not $last -or -not $dept) {
        Write-Log "Skipping row with a blank required field: '$first' '$last' '$dept'" 'WARN'
        continue
    }

    $fullName = "$first $last"
    $deptOU   = "OU=$dept,$usersOU"

    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$deptOU'")) {
        Write-Log "No OU for department '$dept' (${fullName}). Run New-LabOUStructure.ps1 or fix the CSV." 'WARN'
        [pscustomobject]@{ SamAccountName = ''; Name = $fullName; Department = $dept; TempPassword = ''; Status = 'Skipped: department OU not found' }
        continue
    }

    $existing = Get-ADUser -Filter "GivenName -eq '$first' -and Surname -eq '$last'" -SearchBase $deptOU -SearchScope OneLevel
    if ($existing) {
        Write-Log "Skipping ${fullName}: already exists as $($existing.SamAccountName)" 'WARN'
        [pscustomobject]@{ SamAccountName = $existing.SamAccountName; Name = $fullName; Department = $dept; TempPassword = ''; Status = 'Skipped: already exists' }
        continue
    }

    $sam      = Get-UniqueSamAccountName -First $first -Last $last
    $password = New-TempPassword

    $userParams = @{
        Name                  = $fullName
        GivenName             = $first
        Surname               = $last
        DisplayName           = $fullName
        SamAccountName        = $sam
        UserPrincipalName     = "$sam@$upnSuffix"
        Department            = $dept
        Path                  = $deptOU
        AccountPassword       = (ConvertTo-SecureString $password -AsPlainText -Force)
        ChangePasswordAtLogon = $true
        Enabled               = $true
    }
    if ($title) { $userParams.Title = $title }

    if ($PSCmdlet.ShouldProcess("$fullName ($sam)", "Create user in $deptOU")) {
        try {
            New-ADUser @userParams

            $group = "GG_$dept"
            if (Get-ADGroup -Filter "Name -eq '$group'") {
                Add-ADGroupMember -Identity $group -Members $sam
            }
            else {
                Write-Log "Group $group not found; $sam was created but not added to a group" 'WARN'
            }

            Write-Log "Created $sam ($fullName) in $deptOU"
            [pscustomobject]@{ SamAccountName = $sam; Name = $fullName; Department = $dept; TempPassword = $password; Status = 'Created' }
        }
        catch {
            Write-Log "Failed to create ${sam}: $($_.Exception.Message)" 'ERROR'
            [pscustomobject]@{ SamAccountName = $sam; Name = $fullName; Department = $dept; TempPassword = ''; Status = "Failed: $($_.Exception.Message)" }
        }
    }
    else {
        # -WhatIf preview row
        [pscustomobject]@{ SamAccountName = $sam; Name = $fullName; Department = $dept; TempPassword = ''; Status = 'WhatIf' }
    }
}

# --- Output -----------------------------------------------------------------
$results | Format-Table SamAccountName, Name, Department, Status -AutoSize

$created = @($results | Where-Object Status -eq 'Created')
if ($created.Count -gt 0) {
    $results | Export-Csv -Path $OutputPath -NoTypeInformation -WhatIf:$false
    Write-Log "Results (with temp passwords) written to $OutputPath. Delete this file once passwords are handed off."
}

$summary = $results | Group-Object { ($_.Status -split ':')[0] } | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Log "Finished. $($summary -join ', ')"
