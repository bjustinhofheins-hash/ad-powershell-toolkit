<#
.SYNOPSIS
    Creates the "U - Standard User Restrictions" GPO: blocks Control Panel/Settings and the
    command prompt for standard users, with IT exempted by a Deny on Apply Group Policy.

.DESCRIPTION
    Settings (User Configuration, set as registry-based policy):
      - Prohibit access to Control Panel and PC settings
            HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer  NoControlPanel = 1
      - Prevent access to the command prompt (logon scripts still allowed)
            HKCU\Software\Policies\Microsoft\Windows\System                  DisableCMD     = 2
            (1 would also block batch-file logon scripts)

    Linked to OU=Users,OU=<Root>.

    Exemptions: each group in -ExemptGroups gets "Apply Group Policy: Deny" on the GPO.
    Set-GPPermission can only grant permissions, so the Deny is written directly to the
    GPO object's ACL in Active Directory (the same thing GPMC's Delegation > Advanced does).

    Idempotent and supports -WhatIf.

.PARAMETER GpoName
    Default: "U - Standard User Restrictions"

.PARAMETER RootOUName
    Top-level OU from New-LabOUStructure.ps1. Default: HomeLab

.PARAMETER ExemptGroups
    Groups that should NOT receive the policy. Default: GG_IT

.EXAMPLE
    .\New-StandardUserRestrictionsGPO.ps1 -WhatIf

.EXAMPLE
    .\New-StandardUserRestrictionsGPO.ps1
#>
#Requires -Modules ActiveDirectory, GroupPolicy
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$GpoName = 'U - Standard User Restrictions',
    [string]$RootOUName = 'HomeLab',
    [string[]]$ExemptGroups = @('GG_IT')
)

$ErrorActionPreference = 'Stop'

$domain   = Get-ADDomain
$targetOU = "OU=Users,OU=$RootOUName,$($domain.DistinguishedName)"

# GUID of the "Apply Group Policy" extended right (same in every AD forest)
$applyGpoRight = [Guid]'edacfd8f-ffb3-11d1-b41d-00a0c968f939'

$settings = @(
    @{ Label = 'Prohibit Control Panel and PC settings'
       Key   = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'
       Name  = 'NoControlPanel'; Value = 1 },
    @{ Label = 'Prevent access to the command prompt (scripts allowed)'
       Key   = 'HKCU\Software\Policies\Microsoft\Windows\System'
       Name  = 'DisableCMD'; Value = 2 }
)

# --- 1. GPO -------------------------------------------------------------------
$gpo = Get-GPO -Name $GpoName -ErrorAction SilentlyContinue
if ($gpo) {
    Write-Host "[skip]   GPO    $GpoName" -ForegroundColor DarkGray
}
elseif ($PSCmdlet.ShouldProcess($GpoName, 'Create GPO')) {
    $gpo = New-GPO -Name $GpoName -Comment 'Blocks Control Panel/Settings and cmd for standard users. IT exempted via Deny Apply.'
    Write-Host "[create] GPO    $GpoName" -ForegroundColor Green
}

# --- 2. Settings --------------------------------------------------------------
foreach ($s in $settings) {
    if (-not $gpo) { Write-Host "[whatif] Set    $($s.Label)" -ForegroundColor DarkGray; continue }

    $current = Get-GPRegistryValue -Guid $gpo.Id -Key $s.Key -ValueName $s.Name -ErrorAction SilentlyContinue
    if ($current -and $current.Value -eq $s.Value) {
        Write-Host "[skip]   Set    $($s.Label)" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($GpoName, "Set $($s.Label) ($($s.Name) = $($s.Value))")) {
        Set-GPRegistryValue -Guid $gpo.Id -Key $s.Key -ValueName $s.Name -Type DWord -Value $s.Value | Out-Null
        Write-Host "[set]    $($s.Label)" -ForegroundColor Green
    }
}

# --- 3. Link ------------------------------------------------------------------
$linked = (Get-GPInheritance -Target $targetOU).GpoLinks | Where-Object DisplayName -eq $GpoName
if ($linked) {
    Write-Host "[skip]   Link   $targetOU" -ForegroundColor DarkGray
}
elseif ($gpo -and $PSCmdlet.ShouldProcess($targetOU, "Link $GpoName")) {
    New-GPLink -Guid $gpo.Id -Target $targetOU -LinkEnabled Yes | Out-Null
    Write-Host "[create] Link   $targetOU" -ForegroundColor Green
}
elseif (-not $gpo) {
    Write-Host "[whatif] Link   $targetOU" -ForegroundColor DarkGray
}

# --- 4. Exemptions (Deny Apply Group Policy) ----------------------------------
foreach ($groupName in $ExemptGroups) {
    $group = Get-ADGroup -Filter "Name -eq '$groupName'"
    if (-not $group) { Write-Host "[warn]   Group $groupName not found; not exempted" -ForegroundColor Yellow; continue }
    if (-not $gpo)   { Write-Host "[whatif] Deny   Apply Group Policy for $groupName" -ForegroundColor DarkGray; continue }

    $gpoDN  = "CN={$($gpo.Id)},CN=Policies,CN=System,$($domain.DistinguishedName)"
    $adGpo  = [ADSI]"LDAP://$gpoDN"
    $sec    = $adGpo.ObjectSecurity

    $hasDeny = $sec.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.IdentityReference -eq $group.SID -and
        $_.AccessControlType -eq 'Deny' -and
        $_.ObjectType -eq $applyGpoRight
    }

    if ($hasDeny) {
        Write-Host "[skip]   Deny   Apply Group Policy for $groupName" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess("$GpoName", "Deny Apply Group Policy to $groupName")) {
        $rule = [System.DirectoryServices.ActiveDirectoryAccessRule]::new(
            $group.SID, 'ExtendedRight', 'Deny', $applyGpoRight)
        $sec.AddAccessRule($rule)
        $adGpo.CommitChanges()
        Write-Host "[set]    Deny   Apply Group Policy for $groupName" -ForegroundColor Green
    }
}

Write-Host "`nDone. Verify with:" -ForegroundColor Cyan
Write-Host "  Get-GPPermission -Name '$GpoName' -All | Format-Table Trustee, Permission, Denied"
Write-Host "  Get-GPOReport -Name '$GpoName' -ReportType Html -Path `$env:USERPROFILE\Desktop\gpo-report.html"
