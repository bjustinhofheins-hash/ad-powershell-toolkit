<#
.SYNOPSIS
    Creates the baseline OU and security group structure for the homelab.local AD lab.

.DESCRIPTION
    Builds this layout under the domain root:

        HomeLab
        ├── Users
        │   ├── IT, HR, Finance, Sales, Operations
        ├── Computers
        │   ├── Workstations
        │   └── Servers
        ├── Groups              (GG_<Department> global security groups)
        ├── Service Accounts
        └── Disabled Users

    Idempotent: safe to re-run. Anything that already exists is skipped.
    Supports -WhatIf to preview every change without making it.

.PARAMETER RootOUName
    Name of the top-level OU. Default: HomeLab

.PARAMETER Departments
    Department OUs to create under Users (one GG_<Dept> group is created per department).

.PARAMETER RedirectDefaultComputers
    Also run redircmp so newly domain-joined computers land in Workstations
    instead of the default CN=Computers container (which GPOs can't target).

.EXAMPLE
    .\New-LabOUStructure.ps1 -WhatIf

.EXAMPLE
    .\New-LabOUStructure.ps1 -RedirectDefaultComputers
#>
#Requires -Modules ActiveDirectory
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$RootOUName = 'HomeLab',
    [string[]]$Departments = @('IT', 'HR', 'Finance', 'Sales', 'Operations'),
    [switch]$RedirectDefaultComputers
)

$ErrorActionPreference = 'Stop'
$domainDN = (Get-ADDomain).DistinguishedName

function New-OUIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Path
    )
    $dn = "OU=$Name,$Path"
    if (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$dn'") {
        Write-Host "[skip]   OU    $dn" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($dn, 'Create OU')) {
        New-ADOrganizationalUnit -Name $Name -Path $Path -ProtectedFromAccidentalDeletion $true
        Write-Host "[create] OU    $dn" -ForegroundColor Green
    }
    return $dn
}

function New-GroupIfMissing {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Path,
        [string]$Description
    )
    if (Get-ADGroup -Filter "Name -eq '$Name'") {
        Write-Host "[skip]   Group $Name" -ForegroundColor DarkGray
    }
    elseif ($PSCmdlet.ShouldProcess($Name, "Create global security group in $Path")) {
        New-ADGroup -Name $Name -SamAccountName $Name -GroupScope Global `
            -GroupCategory Security -Path $Path -Description $Description
        Write-Host "[create] Group $Name" -ForegroundColor Green
    }
}

# --- Top level --------------------------------------------------------------
$rootOU = New-OUIfMissing -Name $RootOUName -Path $domainDN

# --- Users + department OUs ------------------------------------------------
$usersOU = New-OUIfMissing -Name 'Users' -Path $rootOU
foreach ($dept in $Departments) {
    New-OUIfMissing -Name $dept -Path $usersOU | Out-Null
}

# --- Computers --------------------------------------------------------------
$computersOU    = New-OUIfMissing -Name 'Computers' -Path $rootOU
$workstationsOU = New-OUIfMissing -Name 'Workstations' -Path $computersOU
New-OUIfMissing -Name 'Servers' -Path $computersOU | Out-Null

# --- Groups, service accounts, disabled users ------------------------------
$groupsOU = New-OUIfMissing -Name 'Groups' -Path $rootOU
New-OUIfMissing -Name 'Service Accounts' -Path $rootOU | Out-Null
New-OUIfMissing -Name 'Disabled Users' -Path $rootOU | Out-Null

foreach ($dept in $Departments) {
    New-GroupIfMissing -Name "GG_$dept" -Path $groupsOU -Description "All $dept department users"
}

# --- Optional: send new computer joins to Workstations ----------------------
if ($RedirectDefaultComputers -and $PSCmdlet.ShouldProcess($workstationsOU, 'Redirect default computers container (redircmp)')) {
    redircmp.exe $workstationsOU
}

Write-Host "`nDone. Verify with:" -ForegroundColor Cyan
Write-Host "  Get-ADOrganizationalUnit -Filter * -SearchBase '$rootOU' | Select-Object DistinguishedName"
