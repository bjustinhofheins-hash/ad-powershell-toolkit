#Requires -Version 5.1
#Requires -Modules ActiveDirectory, GroupPolicy
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Creates the "U - Drive Mappings" GPO with Group Policy Preference drive maps and links it to
    the HomeLab Users OU.

.DESCRIPTION
    Builds the GPO entirely from code:
      1. Creates the GPO if it does not exist.
      2. Writes User\Preferences\Drives\Drives.xml in SYSVOL (GPP drive maps, action = Update).
      3. Registers the Drive Maps client-side extension on the GPO (gPCUserExtensionNames).
      4. Bumps the GPO's user version (AD and GPT.INI) so clients pick up the change.
      5. Links the GPO to OU=<TargetOUName>,OU=<RootOUName>.

    Default mappings:
      S: -> \\<FileServer>\Departments   (access-based enumeration shows each user only their dept)
      P: -> \\<FileServer>\Public

    Idempotent: compares the existing Drives.xml (letter, path, label, action), extension
    registration and link with the desired state, and only changes what differs. Supports -WhatIf.
    Logs to C:\Logs\.

    Run New-LabOUStructure.ps1 and New-DepartmentShares.ps1 first.

.EXAMPLE
    .\New-DriveMappingsGPO.ps1 -WhatIf -Verbose

.EXAMPLE
    .\New-DriveMappingsGPO.ps1 -Verbose
    Then on a domain-joined client, signed in as a standard user:
        gpupdate /force   (sign out and back in)
        net use
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$GpoName      = 'U - Drive Mappings',
    [string]$RootOUName   = 'HomeLab',
    [string]$TargetOUName = 'Users',
    [string]$FileServer   = $env:COMPUTERNAME,
    [hashtable[]]$DriveMaps = @(
        @{ Letter = 'S'; Share = 'Departments'; Label = 'Departments' },
        @{ Letter = 'P'; Share = 'Public';      Label = 'Public' }
    ),
    [string]$LogPath = 'C:\Logs'
)

$ErrorActionPreference = 'Stop'

# Logging works even under -WhatIf.
if (-not (Test-Path $LogPath)) { New-Item -ItemType Directory -Path $LogPath -Force -WhatIf:$false | Out-Null }
$script:logFile = Join-Path $LogPath ('New-DriveMappingsGPO_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Add-Content -Path $script:logFile -Value $line -WhatIf:$false
    Write-Verbose $line
}

# GPP Drive Maps client-side extension + its GPMC editor tool, as stored in gPCUserExtensionNames.
$cseDriveMaps  = '5794DAFD-BE60-433F-88A2-1A31939AC01F'
$extensionList = '[{00000000-0000-0000-0000-000000000000}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}]' +
                 '[{5794DAFD-BE60-433F-88A2-1A31939AC01F}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}]'

try {
    # --- Environment -----------------------------------------------------------------------------
    $domain   = Get-ADDomain
    $pdc      = $domain.PDCEmulator
    $targetOU = "OU=$TargetOUName,OU=$RootOUName,$($domain.DistinguishedName)"
    $null     = Get-ADOrganizationalUnit -Identity $targetOU -Server $pdc   # fails loudly if missing

    Write-Log "Domain: $($domain.DNSRoot); PDC emulator: $pdc; target OU: $targetOU"

    foreach ($m in $DriveMaps) {
        if ($m.Letter -notmatch '^[D-Za-z]$' -or $m.Letter -match '^[A-Ca-c]$') { throw "Invalid drive letter '$($m.Letter)'." }
        $unc = "\\$FileServer\$($m.Share)"
        if (-not (Test-Path $unc)) { Write-Log "Share $unc is not reachable yet; mapping it anyway." -Level WARN }
    }

    # Desired state as comparable strings: LETTER|PATH|LABEL|ACTION
    $desired = @($DriveMaps | ForEach-Object {
        '{0}|{1}|{2}|U' -f $_.Letter.ToUpper(), "\\$FileServer\$($_.Share)", $_.Label
    } | Sort-Object)

    # --- 1. GPO ----------------------------------------------------------------------------------
    $gpo = Get-GPO -Name $GpoName -Server $pdc -ErrorAction SilentlyContinue
    if ($gpo) {
        Write-Log "GPO exists: $GpoName ($($gpo.Id))"
    }
    elseif ($PSCmdlet.ShouldProcess($GpoName, 'Create GPO')) {
        $gpo = New-GPO -Name $GpoName -Server $pdc -Comment 'GPP drive maps (S: Departments, P: Public). Managed by New-DriveMappingsGPO.ps1.'
        Write-Log "Created GPO: $GpoName ($($gpo.Id))"
    }

    if (-not $gpo) {
        Write-Log "WhatIf: would write Drives.xml [$($desired -join '; ')], register the Drive Maps extension and link to $targetOU."
        return
    }

    $guid      = '{' + $gpo.Id.ToString().ToUpper() + '}'
    $gpoRoot   = "\\$pdc\SYSVOL\$($domain.DNSRoot)\Policies\$guid"
    $drivesDir = Join-Path $gpoRoot 'User\Preferences\Drives'
    $drivesXml = Join-Path $drivesDir 'Drives.xml'
    $gptIni    = Join-Path $gpoRoot 'GPT.INI'
    $gpoDn     = "CN=$guid,CN=Policies,CN=System,$($domain.DistinguishedName)"

    $needsVersionBump = $false

    # --- 2. Drives.xml ---------------------------------------------------------------------------
    $current = @()
    if (Test-Path $drivesXml) {
        [xml]$existing = Get-Content -Path $drivesXml -Raw
        $current = @(foreach ($d in $existing.SelectNodes('/Drives/Drive')) {
            '{0}|{1}|{2}|{3}' -f $d.Properties.letter.ToUpper(), $d.Properties.path, $d.Properties.label, $d.Properties.action
        }) | Sort-Object
    }

    if (($current -join ';') -eq ($desired -join ';')) {
        Write-Log 'Drives.xml already matches the desired drive maps. No change.'
    }
    elseif ($PSCmdlet.ShouldProcess($drivesXml, "Write drive maps [$($desired -join '; ')]")) {
        $changed = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
        [void]$sb.AppendLine('<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}">')
        foreach ($m in $DriveMaps) {
            $letter = $m.Letter.ToUpper()
            $path   = [System.Security.SecurityElement]::Escape("\\$FileServer\$($m.Share)")
            $label  = [System.Security.SecurityElement]::Escape($m.Label)
            $uid    = '{' + [guid]::NewGuid().ToString().ToUpper() + '}'
            [void]$sb.AppendLine("  <Drive clsid=`"{935D1B74-9CB8-4e3c-9914-7DD559B7A417}`" name=`"${letter}:`" status=`"${letter}:`" image=`"2`" changed=`"$changed`" uid=`"$uid`" bypassErrors=`"1`">")
            [void]$sb.AppendLine("    <Properties action=`"U`" thisDrive=`"NOCHANGE`" allDrives=`"NOCHANGE`" userName=`"`" path=`"$path`" label=`"$label`" persistent=`"0`" useLetter=`"1`" letter=`"$letter`"/>")
            [void]$sb.AppendLine('  </Drive>')
        }
        [void]$sb.AppendLine('</Drives>')

        if (-not (Test-Path $drivesDir)) { New-Item -ItemType Directory -Path $drivesDir -Force | Out-Null }
        [System.IO.File]::WriteAllText($drivesXml, $sb.ToString(), [System.Text.UTF8Encoding]::new($false))
        Write-Log "Wrote $drivesXml [$($desired -join '; ')] (previously: [$($current -join '; ')])"
        $needsVersionBump = $true
    }

    # --- 3. Register the Drive Maps extension ----------------------------------------------------
    $adGpo = Get-ADObject -Identity $gpoDn -Properties gPCUserExtensionNames -Server $pdc
    $ext   = ([string]$adGpo.gPCUserExtensionNames).Trim()
    if ($ext -match $cseDriveMaps) {
        Write-Log 'Drive Maps extension already registered on the GPO.'
    }
    elseif ($ext) {
        throw "GPO '$GpoName' already has other user extensions ($ext). This script manages a dedicated GPO and will not merge into it."
    }
    elseif ($PSCmdlet.ShouldProcess($GpoName, 'Register Drive Maps client-side extension')) {
        Set-ADObject -Identity $gpoDn -Replace @{ gPCUserExtensionNames = $extensionList } -Server $pdc
        Write-Log 'Registered Drive Maps extension (gPCUserExtensionNames).'
        $needsVersionBump = $true
    }

    # --- 4. Bump the user version so clients re-process the GPO ----------------------------------
    if ($needsVersionBump) {
        $adGpo      = Get-ADObject -Identity $gpoDn -Properties versionNumber -Server $pdc
        $newVersion = [int]$adGpo.versionNumber + 65536   # user version = high 16 bits
        Set-ADObject -Identity $gpoDn -Replace @{ versionNumber = $newVersion } -Server $pdc

        $gpt = Get-Content -Path $gptIni -Encoding Ascii
        $gpt = $gpt -replace '^(Version=)\d+$', "`${1}$newVersion"
        Set-Content -Path $gptIni -Value $gpt -Encoding Ascii
        Write-Log "GPO version bumped to $newVersion (AD and GPT.INI)."
    }

    # --- 5. Link ---------------------------------------------------------------------------------
    $linked = (Get-GPInheritance -Target $targetOU -Server $pdc).GpoLinks | Where-Object { $_.GpoId -eq $gpo.Id }
    if ($linked) {
        Write-Log "Already linked to $targetOU."
    }
    elseif ($PSCmdlet.ShouldProcess($targetOU, "Link GPO '$GpoName'")) {
        New-GPLink -Guid $gpo.Id -Target $targetOU -LinkEnabled Yes -Server $pdc | Out-Null
        Write-Log "Linked to $targetOU."
    }

    Write-Log "Log: $script:logFile"
    [pscustomobject]@{
        Gpo       = $GpoName
        GpoId     = $gpo.Id
        DriveMaps = $desired -join '; '
        LinkedTo  = $targetOU
    }
}
catch {
    Write-Log $_.Exception.Message -Level ERROR
    throw
}
