<#
.SYNOPSIS
    Builds department file shares with AGDLP permissions and access-based enumeration.

.DESCRIPTION
    Creates:

      C:\Shares\Departments          -> shared as \\<server>\Departments
          \IT  \HR  \Finance  \Sales  \Operations
      C:\Shares\Public               -> shared as \\<server>\Public

    Permissions follow AGDLP (Accounts -> Global groups -> Domain Local groups -> Permissions):

      GG_Finance (global, by role)  ─member of─>  DL_Share_Finance_RW (domain local, by resource)
                                                        │
                                                        └─ Modify on C:\Shares\Departments\Finance

    For each department:
      - DL_Share_<Dept>_RW  -> Modify          (GG_<Dept> is nested in here)
      - DL_Share_<Dept>_RO  -> Read & Execute  (created empty, e.g. for auditors later)
    For Public:
      - DL_Share_Public_RW  -> Modify          (Domain Users is nested in here)

    Share permissions are left wide open (Authenticated Users: Full Control) and NTFS does
    the real access control. That's the standard practice: one place to manage permissions.

    Access-based enumeration is enabled on \\<server>\Departments, so users browsing it
    only see the department folders they have access to.

    Inheritance from C:\ is removed on every folder. By default C:\ lets BUILTIN\Users
    read everything, which would silently give everyone access to all departments.

    Idempotent and supports -WhatIf.

.PARAMETER Departments
    Department folders to create. Must match the GG_<Dept> groups from New-LabOUStructure.ps1.

.PARAMETER ShareRoot
    Base folder on disk. Default: C:\Shares

.PARAMETER RootOUName
    Top-level OU from New-LabOUStructure.ps1. Default: HomeLab

.EXAMPLE
    .\New-DepartmentShares.ps1 -WhatIf

.EXAMPLE
    .\New-DepartmentShares.ps1
#>
#Requires -Modules ActiveDirectory, SmbShare
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$Departments = @('IT', 'HR', 'Finance', 'Sales', 'Operations'),
    [string]$ShareRoot = 'C:\Shares',
    [string]$RootOUName = 'HomeLab'
)

$ErrorActionPreference = 'Stop'

$domain    = Get-ADDomain
$domainSid = $domain.DomainSID.Value
$groupsOU  = "OU=Groups,OU=$RootOUName,$($domain.DistinguishedName)"

# Well-known SIDs, so this works regardless of OS language
$sidSystem   = [System.Security.Principal.SecurityIdentifier]'S-1-5-18'
$sidAdmins   = [System.Security.Principal.SecurityIdentifier]'S-1-5-32-544'
$sidDomUsers = [System.Security.Principal.SecurityIdentifier]"$domainSid-513"

# --- Helpers ------------------------------------------------------------------
function New-FolderIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Path)
    if (Test-Path $Path) {
        Write-Host "[skip]   Folder $Path" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($Path, 'Create folder')) {
        New-Item -ItemType Directory -Path $Path | Out-Null
        Write-Host "[create] Folder $Path" -ForegroundColor Green
    }
}

function New-DLGroupIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Name, [string]$Description)
    if (Get-ADGroup -Filter "Name -eq '$Name'") {
        Write-Host "[skip]   Group  $Name" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($Name, "Create domain local group in $groupsOU")) {
        New-ADGroup -Name $Name -SamAccountName $Name -GroupScope DomainLocal `
            -GroupCategory Security -Path $groupsOU -Description $Description
        Write-Host "[create] Group  $Name" -ForegroundColor Green
    }
}

function Add-NestedMember {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Member)
    $g = Get-ADGroup -Filter "Name -eq '$Group'"
    if (-not $g) { Write-Host "[whatif] Nest   $Member -> $Group (group not created yet)" -ForegroundColor DarkGray; return }
    $already = Get-ADGroupMember -Identity $g | Where-Object { $_.SamAccountName -eq $Member }
    if ($already) {
        Write-Host "[skip]   Nest   $Member -> $Group" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess("$Member -> $Group", 'Nest group')) {
        Add-ADGroupMember -Identity $g -Members $Member
        Write-Host "[create] Nest   $Member -> $Group" -ForegroundColor Green
    }
}

function Get-GroupSid {
    param([Parameter(Mandatory)][string]$Name)
    $g = Get-ADGroup -Filter "Name -eq '$Name'"
    if ($g) { $g.SID } else { $null }
}

function Set-FolderAcl {
    <#
        Replaces the folder's DACL with exactly the rules given, with inheritance from
        the parent turned off. Each rule: @{ Sid; Rights; ThisFolderOnly }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][hashtable[]]$Rules
    )
    if (-not (Test-Path $Path)) { Write-Host "[whatif] ACL    $Path (folder not created yet)" -ForegroundColor DarkGray; return }

    $desc = ($Rules | ForEach-Object {
        $scope = if ($_.ThisFolderOnly) { ' (this folder only)' } else { '' }
        '{0}: {1}{2}' -f $_.Label, $_.Rights, $scope
    }) -join '; '

    if (-not $PSCmdlet.ShouldProcess($Path, "Set NTFS permissions -> $desc")) { return }

    $dir = Get-Item -Path $Path
    $acl = $dir.GetAccessControl('Access')

    # Turn off inheritance and drop inherited entries, then clear any explicit ones
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($r in @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
        [void]$acl.RemoveAccessRuleSpecific($r)
    }

    foreach ($rule in $Rules) {
        if (-not $rule.Sid) { Write-Host "[warn]   Skipping $($rule.Label) on ${Path}: group not found" -ForegroundColor Yellow; continue }
        $inherit = if ($rule.ThisFolderOnly) { 'None' } else { 'ContainerInherit, ObjectInherit' }
        $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
            $rule.Sid, $rule.Rights, $inherit, 'None', 'Allow'))
    }

    $dir.SetAccessControl($acl)
    Write-Host "[set]    ACL    $Path" -ForegroundColor Green
}

function New-ShareIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Path,
        [string]$Description,
        [switch]$AccessBased
    )
    $existing = Get-SmbShare -Name $Name -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Host "[skip]   Share  \\$env:COMPUTERNAME\$Name" -ForegroundColor DarkGray
        if ($AccessBased -and $existing.FolderEnumerationMode -ne 'AccessBased' -and
            $PSCmdlet.ShouldProcess($Name, 'Enable access-based enumeration')) {
            Set-SmbShare -Name $Name -FolderEnumerationMode AccessBased -Force
            Write-Host "[set]    ABE on $Name" -ForegroundColor Green
        }
    }
    elseif ($PSCmdlet.ShouldProcess("\\$env:COMPUTERNAME\$Name -> $Path", 'Create SMB share')) {
        $params = @{
            Name        = $Name
            Path        = $Path
            Description = $Description
            FullAccess  = @('NT AUTHORITY\Authenticated Users', 'BUILTIN\Administrators')
        }
        if ($AccessBased) { $params.FolderEnumerationMode = 'AccessBased' }
        New-SmbShare @params | Out-Null
        Write-Host "[create] Share  \\$env:COMPUTERNAME\$Name$(if ($AccessBased) { ' (access-based enumeration)' })" -ForegroundColor Green
    }
}

# Admin + SYSTEM always get Full Control, inherited down the tree
function Get-BaseRules {
    @(
        @{ Label = 'SYSTEM';         Sid = $sidSystem; Rights = 'FullControl' },
        @{ Label = 'Administrators'; Sid = $sidAdmins; Rights = 'FullControl' }
    )
}

# --- Folders ------------------------------------------------------------------
$deptRoot   = Join-Path $ShareRoot 'Departments'
$publicPath = Join-Path $ShareRoot 'Public'

New-FolderIfMissing -Path $ShareRoot
New-FolderIfMissing -Path $deptRoot
New-FolderIfMissing -Path $publicPath
foreach ($dept in $Departments) { New-FolderIfMissing -Path (Join-Path $deptRoot $dept) }

# --- Groups (the "DL" in AGDLP) and nesting (the "G into DL") --------------------
foreach ($dept in $Departments) {
    New-DLGroupIfMissing -Name "DL_Share_${dept}_RW" -Description "Modify on \\$env:COMPUTERNAME\Departments\$dept"
    New-DLGroupIfMissing -Name "DL_Share_${dept}_RO" -Description "Read on \\$env:COMPUTERNAME\Departments\$dept"

    if (Get-ADGroup -Filter "Name -eq 'GG_$dept'") {
        Add-NestedMember -Group "DL_Share_${dept}_RW" -Member "GG_$dept"
    }
    else {
        Write-Host "[warn]   GG_$dept not found; run New-LabOUStructure.ps1. DL_Share_${dept}_RW left empty." -ForegroundColor Yellow
    }
}
New-DLGroupIfMissing -Name 'DL_Share_Public_RW' -Description "Modify on \\$env:COMPUTERNAME\Public"
Add-NestedMember -Group 'DL_Share_Public_RW' -Member 'Domain Users'

# --- NTFS permissions (the "P") ---------------------------------------------------
# C:\Shares: admins only. Nobody browses here directly.
Set-FolderAcl -Path $ShareRoot -Rules (Get-BaseRules)

# Departments root: everyone can open it and see the list; ABE hides what they can't read
Set-FolderAcl -Path $deptRoot -Rules ((Get-BaseRules) + @(
    @{ Label = 'Domain Users'; Sid = $sidDomUsers; Rights = 'ReadAndExecute'; ThisFolderOnly = $true }
))

foreach ($dept in $Departments) {
    Set-FolderAcl -Path (Join-Path $deptRoot $dept) -Rules ((Get-BaseRules) + @(
        @{ Label = "DL_Share_${dept}_RW"; Sid = (Get-GroupSid "DL_Share_${dept}_RW"); Rights = 'Modify' },
        @{ Label = "DL_Share_${dept}_RO"; Sid = (Get-GroupSid "DL_Share_${dept}_RO"); Rights = 'ReadAndExecute' }
    ))
}

Set-FolderAcl -Path $publicPath -Rules ((Get-BaseRules) + @(
    @{ Label = 'DL_Share_Public_RW'; Sid = (Get-GroupSid 'DL_Share_Public_RW'); Rights = 'Modify' }
))

# --- SMB shares -------------------------------------------------------------------
New-ShareIfMissing -Name 'Departments' -Path $deptRoot -Description 'Department folders (AGDLP, access-based enumeration)' -AccessBased
New-ShareIfMissing -Name 'Public' -Path $publicPath -Description 'Company-wide shared folder'

Write-Host "`nDone. Verify with:" -ForegroundColor Cyan
Write-Host '  Get-SmbShare Departments, Public | Format-Table Name, Path, FolderEnumerationMode'
Write-Host "  (Get-Acl $deptRoot\Finance).Access | Format-Table IdentityReference, FileSystemRights, IsInherited"
