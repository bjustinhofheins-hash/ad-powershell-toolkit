<#
.SYNOPSIS
    Offboards one or more AD users: disable, scramble password, strip groups, move to Disabled Users.

.DESCRIPTION
    For each user:
      1. Saves a snapshot of their group memberships and key attributes to a CSV
         (so access can be restored if someone was offboarded by mistake)
      2. Disables the account
      3. Resets the password to a random value (kills any password someone may know)
      4. Removes them from every group except their primary group (Domain Users)
      5. Stamps the Description with date, admin, and reason/ticket
      6. Moves the account to OU=Disabled Users,OU=<Root>

    Safety rails:
      - Refuses to touch members of privileged groups (Domain Admins, Enterprise Admins,
        Schema Admins, Administrators) or the built-in Administrator unless -Force is used
      - Refuses to offboard the account running the script
      - Supports -WhatIf and -Confirm

    The account is disabled, not deleted. Deletion is a separate decision, normally
    made after a retention period (e.g. 30-90 days).

.PARAMETER Identity
    SamAccountName(s) of the users to offboard. Accepts pipeline input.

.PARAMETER Reason
    Ticket number or short reason, written to the account's Description. Required.

.PARAMETER RootOUName
    Top-level OU created by New-LabOUStructure.ps1. Default: HomeLab

.PARAMETER SnapshotDir
    Where the pre-offboarding snapshot CSVs go. Default: C:\Logs\Offboarding

.PARAMETER LogPath
    Log file location. Default: C:\Logs\Disable-DepartedUser.log

.PARAMETER Force
    Allow offboarding members of privileged groups.

.EXAMPLE
    .\Disable-DepartedUser.ps1 -Identity jhayes -Reason "TICKET-1042 resigned" -WhatIf

.EXAMPLE
    'bmoreno','lcastillo' | .\Disable-DepartedUser.ps1 -Reason "TICKET-1050 Sales restructure"
#>
#Requires -Modules ActiveDirectory
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('SamAccountName')]
    [string[]]$Identity,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Reason,

    [string]$RootOUName = 'HomeLab',

    [string]$SnapshotDir = 'C:\Logs\Offboarding',

    [string]$LogPath = 'C:\Logs\Disable-DepartedUser.log',

    [switch]$Force
)

begin {
    $ErrorActionPreference = 'Stop'

    $domain     = Get-ADDomain
    $disabledOU = "OU=Disabled Users,OU=$RootOUName,$($domain.DistinguishedName)"
    $runBy      = $env:USERNAME
    $stamp      = Get-Date -Format 'yyyy-MM-dd'
    $rng        = [System.Security.Cryptography.RandomNumberGenerator]::Create()

    foreach ($dir in (Split-Path $LogPath -Parent), $SnapshotDir) {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -WhatIf:$false | Out-Null }
    }

    if (-not (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$disabledOU'")) {
        throw "Target OU not found: $disabledOU. Run New-LabOUStructure.ps1 first."
    }

    # Resolve privileged group DNs once, by well-known SID so it works on any domain/language
    $domainSid = $domain.DomainSID.Value
    $privilegedSids = @(
        "$domainSid-512",   # Domain Admins
        "$domainSid-518",   # Schema Admins
        "$domainSid-519",   # Enterprise Admins
        'S-1-5-32-544'      # BUILTIN\Administrators
    )
    $privilegedDNs = foreach ($sid in $privilegedSids) {
        try { (Get-ADGroup -Identity $sid).DistinguishedName } catch { }
    }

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

    function New-ScramblePassword {
        # 32 random bytes -> base64, plus guaranteed complexity characters. Never shown or saved.
        $bytes = [byte[]]::new(32)
        $rng.GetBytes($bytes)
        [Convert]::ToBase64String($bytes) + 'aA1!'
    }

    $results = [System.Collections.Generic.List[object]]::new()
    Write-Log "Offboarding run started by $runBy. Reason: $Reason"
}

process {
    foreach ($id in $Identity) {
        $id = $id.Trim()
        try {
            $user = Get-ADUser -Identity $id -Properties MemberOf, PrimaryGroup, Description, Department, Title, Enabled, DistinguishedName
        }
        catch {
            Write-Log "User '$id' not found" 'ERROR'
            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = 'Failed: not found'; GroupsRemoved = 0 })
            continue
        }

        # --- Safety checks ---------------------------------------------------
        if ($user.SamAccountName -eq $runBy) {
            Write-Log "Refusing to offboard ${id}: that's the account running this script" 'ERROR'
            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = 'Refused: self'; GroupsRemoved = 0 })
            continue
        }

        $isBuiltinAdmin = $user.SID.Value -like '*-500'
        $privMatches    = @($user.MemberOf | Where-Object { $_ -in $privilegedDNs })
        if (($isBuiltinAdmin -or $privMatches) -and -not $Force) {
            Write-Log "Refusing to offboard ${id}: privileged account ($($privMatches -join '; ')). Use -Force if intended." 'ERROR'
            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = 'Refused: privileged'; GroupsRemoved = 0 })
            continue
        }

        if (-not $PSCmdlet.ShouldProcess("$($user.Name) ($id)", "Disable, reset password, remove $(@($user.MemberOf).Count) group(s), move to $disabledOU")) {
            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = 'WhatIf'; GroupsRemoved = @($user.MemberOf).Count })
            continue
        }

        try {
            # 1. Snapshot for rollback
            $snapshotPath = Join-Path $SnapshotDir "$id-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
            $groupRows = foreach ($g in $user.MemberOf) {
                [pscustomobject]@{
                    SamAccountName = $id
                    Name           = $user.Name
                    Department     = $user.Department
                    Title          = $user.Title
                    OriginalOU     = ($user.DistinguishedName -split ',', 2)[1]
                    OldDescription = $user.Description
                    GroupDN        = $g
                }
            }
            if (-not $groupRows) {
                $groupRows = [pscustomobject]@{
                    SamAccountName = $id; Name = $user.Name; Department = $user.Department; Title = $user.Title
                    OriginalOU = ($user.DistinguishedName -split ',', 2)[1]; OldDescription = $user.Description; GroupDN = ''
                }
            }
            $groupRows | Export-Csv -Path $snapshotPath -NoTypeInformation
            Write-Log "${id}: snapshot saved to $snapshotPath"

            # 2. Disable
            Disable-ADAccount -Identity $user
            Write-Log "${id}: account disabled"

            # 3. Scramble password
            Set-ADAccountPassword -Identity $user -Reset -NewPassword (ConvertTo-SecureString (New-ScramblePassword) -AsPlainText -Force)
            Write-Log "${id}: password reset to random value"

            # 4. Remove groups (MemberOf never includes the primary group, so Domain Users stays)
            $removed = 0
            foreach ($g in $user.MemberOf) {
                Remove-ADGroupMember -Identity $g -Members $user -Confirm:$false
                $removed++
            }
            Write-Log "${id}: removed from $removed group(s)"

            # 5. Stamp description
            Set-ADUser -Identity $user -Description "DISABLED $stamp by $runBy - $Reason"

            # 6. Move to Disabled Users
            Move-ADObject -Identity $user.DistinguishedName -TargetPath $disabledOU
            Write-Log "${id}: moved to $disabledOU"

            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = 'Offboarded'; GroupsRemoved = $removed })
        }
        catch {
            Write-Log "${id}: failed partway through: $($_.Exception.Message). Check the snapshot and finish manually." 'ERROR'
            $results.Add([pscustomobject]@{ SamAccountName = $id; Status = "Failed: $($_.Exception.Message)"; GroupsRemoved = $removed })
        }
    }
}

end {
    $results | Format-Table SamAccountName, Status, GroupsRemoved -AutoSize
    $summary = $results | Group-Object { ($_.Status -split ':')[0] } | ForEach-Object { "$($_.Name)=$($_.Count)" }
    Write-Log "Finished. $($summary -join ', ')"
}
