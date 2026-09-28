# AD Lab Notes

Running log of the Active Directory homelab build — decisions made,
issues hit, and how they were resolved. This becomes the basis for
`docs/` in the `ad-powershell-toolkit` repo once the lab is further along.

---

## Environment

- **Host:** ENVY laptop, Ubuntu, 15GB RAM, 4 CPU cores (Intel)
- **Hypervisor:** VirtualBox (installed via `apt`)
- **Guest OS:** Windows Server 2022 Evaluation (downloaded from Microsoft
  Evaluation Center, ISO ~4.7GB)

## Pre-flight checks

- Confirmed hardware virtualization support before installing anything:
  ```bash
  egrep -c '(vmx|svm)' /proc/cpuinfo
  ```
  - Initially returned `0` — Intel VT-x was disabled in BIOS
  - Fixed by rebooting into BIOS (HP: tap Esc/F10 at boot) and enabling
    **Intel Virtualization Technology (VT-x)** under Advanced/System
    Configuration
  - Rechecked after reboot — returned `8`, confirming it was enabled
    across all threads

## VM configuration

- **Name:** AD-DC01
- **Type:** Windows Server 2022 (64-bit)
- **RAM:** 4096 MB
- **CPUs:** 2
- **Disk:** 60GB, VDI, dynamically allocated
- **Firmware:** BIOS (not EFI) — chosen for simplicity; EFI isn't needed
  for this lab and adds unnecessary complexity/boot issues in VirtualBox
- **Network:** Host-only Adapter — switched from initial NAT setup
  network once a client VM is added so it can properly reach the DC

## Installer choices

- **Edition:** Windows Server 2022 Standard (Desktop Experience)
  - Standard over Datacenter — Datacenter is for heavy virtualization
    hosting, not needed for a lab
  - Desktop Experience over Server Core — full GUI makes learning AD DS
    visually easier before moving to PowerShell-only workflows
- **Installation type:** Custom: Install Windows only (advanced)

## Issues hit + fixes

### Optical drive missing from Storage settings
- Accidentally deleted the ISO storage attachment in VM Settings →
  Storage, which removed visibility of the optical drive entirely
- **Fix:** Added a new SATA controller (Storage → Add Controller),
  then right-clicked it → Add Optical Drive → Choose Disk → selected
  the downloaded ISO
- Confirmed **Optical** was checked (and prioritized) under
  Settings → System → Motherboard → Boot Order

### Guest Additions install failed silently ("100% unknown reason")
- First Guest Additions install attempt (via Devices → Insert Guest
  Additions CD image, using VirtualBox's built-in ISO) appeared to
  reach 100% but threw a vague "unknown reason" error
- Symptom: display resize worked, but **right-click and clipboard
  sharing did not** — a partial/broken install, not a full failure
- **Fix:** downloaded a fresh, version-matched Guest Additions ISO
  directly from `https://download.virtualbox.org/virtualbox/7.2.6/`
  (`VBoxGuestAdditions_7.2.6.iso`, matching `vboxmanage --version`
  output of `7.2.6_Ubuntur172322`), manually attached it via
  Settings → Storage (same process as attaching the Windows Server
  ISO), then ran `VBoxWindowsAdditions.exe` from inside the VM and
  reinstalled/repaired
- After reboot: right-click, clipboard (bidirectional), and display
  resize all confirmed working

## Static IP configuration (DC)

- **IP address:** `192.168.56.10`
- **Subnet mask:** `255.255.255.0`
- **Default gateway:** *(blank — Host-only networks have no gateway)*
- **Preferred DNS:** `127.0.0.1` (points at itself, correct once AD DS/DNS
  role is installed)
- DNS encryption (DoH) setting left at default/off — not needed for
  internal AD DNS resolution
- Verified static IP stuck via `ipconfig /all`; confirmed internet
  reachability via `ping 8.8.8.8` before DNS was configured (DNS itself
  correctly failed at this point since nothing was serving it yet —
  expected, not a bug)

## Domain Controller promotion

- Installed **Active Directory Domain Services (AD DS)** role via
  Server Manager → Add Roles and Features (defaults throughout, added
  required management tools when prompted)
- Promoted via **"Promote this server to a domain controller"**:
  - **Deployment:** Add a new forest
  - **Root domain name:** `homelab.local`
  - **DNS server:** left checked (installs DNS alongside AD DS)
  - Set a separate **DSRM (Directory Services Restore Mode) password**
    — distinct from the Administrator login password
  - Ignored the expected "can't create DNS delegation" warning (normal
    for a standalone lab forest)
  - Exported the wizard's configuration via **View script** to
    `Promote-DC.ps1` on the Desktop before installing 
  — this is a reusable `Install-ADDSForest` script for rebuilding the lab later;
    **note: this script currently lives only on the VM desktop, NOT in
    this repo — do not copy it in until the DSRM password is replaced
    with a parameter or interactive prompt**    

## Verification (confirmed working)

- Domain login shows `HOMELAB\Administrator` instead of local-only
  Administrator
- `nslookup homelab.local` resolves to `192.168.56.10` (first query showed
  a one-time "DNS request timed out" line — a normal post-reboot
  hiccup, subsequent queries return instantly)
- **Active Directory Users and Computers** shows the `homelab.local`
  domain with default OUs (Builtin, Computers, Domain Controllers,
  Users)

## Still to do

- [x] Finish Windows Server installation, set local Administrator password
- [x] Install VirtualBox Guest Additions (better resolution, clipboard
      sharing, shared folders)
- [x] Set a static IP on the DC
- [x] Promote server to Domain Controller (install AD DS role, run
      the promotion wizard)
- [ ] Move `Promote-DC.ps1` off the VM desktop, scrub the DSRM
      password out of it, and add it to `ad-powershell-toolkit`
- [ ] Create a Windows 10/11 client VM, join it to the domain
- [x] Switch networking from NAT to host-only/internal so DC and
      client can reach each other
- [ ] Build out initial AD structure (OUs, test users, groups)
- [ ] Start `ad-powershell-toolkit` repo and begin writing/testing
      PowerShell scripts against the live domain

---

## 2026-09-28: OU structure and user lifecycle scripts

### What was built

- **OU structure** (`scripts/setup/New-LabOUStructure.ps1`): a single `HomeLab` OU holding
  `Users` (split into IT, HR, Finance, Sales, and Operations), `Computers` (`Workstations`, `Servers`),
  `Groups`, `Service Accounts`, and `Disabled Users`. It also creates one `GG_<Department>` global
  security group per department.
- **Default computer location redirected** with `redircmp`, so new domain joins land in
  `HomeLab\Computers\Workstations` instead of `CN=Computers`.
- **Bulk onboarding** (`scripts/user-management/New-BulkUsers.ps1`): created 14 users from
  `data/sample-users.csv`. Usernames follow the pattern first initial + last name (`malvarez`), with a number
  appended on collision (`jsmith2`). Each user gets a random 16-character temp password, must change it
  at first logon, and is added to their department group.
- **Offboarding** (`scripts/user-management/Disable-DepartedUser.ps1`): tested on `jhayes`.
  The account was disabled, the password scrambled, `GG_Sales` membership removed, the description stamped
  `DISABLED 2026-09-28 by Administrator - TICKET-1042 resigned`, and the account moved to
  `Disabled Users`. A snapshot CSV of the original groups and OU is in `C:\Logs\Offboarding\`.

### Why these choices

- **Custom OUs instead of the built-in `Users`/`Computers` containers.** Those are containers,
  not OUs, so Group Policy can't be linked to them. Everything under one root OU makes the
  lab's objects easy to find and scope.
- **Department OUs plus department groups.** OUs are for applying policy and delegating
  admin rights; groups are for granting access to resources. They answer different questions,
  so both exist.
- **Disable instead of delete when offboarding.** A deleted account can't be restored
  with its SID and group memberships without the AD Recycle Bin. Disabled accounts can be
  reviewed and then deleted after a retention period.
- **Privileged accounts are identified by SID.** Domain Admins is always `<domainSID>-512`
  regardless of the group's display name or the OS language.

### Getting scripts onto the DC

The DC is on a host-only network with no internet, so it can't `git clone`.

- Added a VirtualBox shared folder (**Devices → Shared Folders**) pointing at
  `~/ad-powershell-toolkit` on the Ubuntu host, with Auto-mount enabled.
- On the DC, copied it locally before running anything:
  `Copy-Item -Recurse \\VBOXSVR\ad-powershell-toolkit C:\Lab\ad-powershell-toolkit`
- Ran `Get-ChildItem -Recurse *.ps1 | Unblock-File`, because files copied from the share
  can be tagged as remote.
- Workflow: edit and commit on Ubuntu, then re-copy to the DC. GitHub stays the source of truth.

### Issues and notes

- **Execution policy.** `Get-ExecutionPolicy -List` showed `LocalMachine: RemoteSigned`,
  the Server 2022 default, so `Set-ExecutionPolicy` wasn't needed. Execution policy
  is a safety net against accidentally running scripts, not a security boundary: `-ExecutionPolicy Bypass`
  gets around it. Real script control is code signing or AppLocker/WDAC.
- **"Directory object not found" on verification.** I ran the verification queries before the
  scripts themselves, so the OUs didn't exist yet. Running the scripts in order fixed it.
- **Truncated columns.** `Format-Table` pushed `MemberOf` off-screen. `Format-List` shows every property.

### Verification commands

```powershell
Get-ADOrganizationalUnit -Filter * -SearchBase "OU=HomeLab,DC=homelab,DC=local" | Select-Object DistinguishedName
Get-ADUser -Filter * -SearchBase "OU=Users,OU=HomeLab,DC=homelab,DC=local" -Properties Department |
    Sort-Object Department | Format-Table SamAccountName, Name, Department
Get-ADGroupMember GG_IT | Select-Object SamAccountName
Get-ADUser jhayes -Properties Description, MemberOf | Format-List Enabled, Description, MemberOf
```

---

## 2026-09-28: Password policy, fine-grained policy, and lockout troubleshooting

### Domain password and lockout policy

Edited the **Default Domain Policy** in GPMC:
Computer Configuration → Policies → Windows Settings → Security Settings → Account Policies

| Setting | Value |
|---|---|
| Minimum password length | 12 |
| Enforce password history | 24 |
| Maximum password age | 365 days |
| Minimum password age | 1 day |
| Complexity requirements | Enabled |
| Account lockout threshold | 5 invalid attempts |
| Account lockout duration | 15 minutes |
| Reset lockout counter after | 15 minutes |

Verified with `gpupdate /force` and `Get-ADDefaultDomainPasswordPolicy`.

**Key point:** the domain password policy only applies from a GPO linked at the
**domain root**. A password policy GPO linked to an OU does nothing for domain accounts
(it only affects local accounts on computers in that OU).

**On the 365-day max age:** current NIST SP 800-63B guidance recommends against
forcing periodic resets without evidence of compromise, because they push users toward
predictable patterns like `Spring2026!` → `Summer2026!`. Long minimum length plus a
lockout threshold does more for security.

### Fine-grained password policy for IT

IT accounts are higher-value targets, so they get a stricter Password Settings Object:

```powershell
New-ADFineGrainedPasswordPolicy -Name "PSO_IT_Staff" -Precedence 10 `
    -MinPasswordLength 16 -PasswordHistoryCount 24 -ComplexityEnabled $true `
    -MaxPasswordAge "180.00:00:00" -MinPasswordAge "1.00:00:00" `
    -LockoutThreshold 3 -LockoutDuration "00:30:00" -LockoutObservationWindow "00:30:00" `
    -ReversibleEncryptionEnabled $false
Add-ADFineGrainedPasswordPolicySubject PSO_IT_Staff -Subjects GG_IT
```

- PSOs are applied to **users or global security groups**, not OUs. Applying it to
  `GG_IT` means anyone added to IT automatically gets the stricter policy.
- `Get-ADUserResultantPasswordPolicy malvarez` returned `PSO_IT_Staff`. For a non-IT
  user it returned nothing, meaning the user falls back to the domain policy.
- When several PSOs apply to one user, the lowest `Precedence` number wins.

### Lockout drill

1. On the Win11 client, entered a wrong password for `HOMELAB\kosei` until the account locked.
2. On the DC:
   ```powershell
   Search-ADAccount -LockedOut | Select-Object SamAccountName, LockedOut
   Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4740} -MaxEvents 5 | Format-List TimeCreated, Message
   ```
   Event **4740** records the locked account and the **caller computer name**, which is the
   machine the bad passwords came from.
3. Unlocked with `Unlock-ADAccount kosei`.

**Why the PDC emulator matters:** every DC forwards failed password attempts to the
PDC emulator, so its Security log is the one place that records every lockout in the
domain. In a multi-DC environment, that's where to look first.

### Tool: `scripts/helpdesk/Get-AccountLockoutInfo.ps1`

Automates the drill above. For each locked account (or the ones named with `-Identity`),
it shows when the lockout happened, the bad-password count, which password policy applies,
and which computer(s) caused the lockout. It flags accounts that locked out 3 or more times
from the same machine, since that usually means a stale saved credential there
(an old mapped drive, a phone with the old Wi-Fi/email password, a scheduled task). With
`-Unlock`, it unlocks the accounts after reporting on them.

```powershell
.\scripts\helpdesk\Get-AccountLockoutInfo.ps1
.\scripts\helpdesk\Get-AccountLockoutInfo.ps1 -Identity kosei -Unlock
```

---

## 2026-09-28: File shares (AGDLP) and Group Policy

### File shares

Built with `scripts/setup/New-DepartmentShares.ps1`:

- `C:\Shares\Departments` shared as `\\AD-DC01\Departments`, with one subfolder per department
  and **access-based enumeration** enabled
- `C:\Shares\Public` shared as `\\AD-DC01\Public`
- Domain local groups created in `HomeLab\Groups`: `DL_Share_<Dept>_RW`, `DL_Share_<Dept>_RO`,
  and `DL_Share_Public_RW`
- Nesting: `GG_<Dept>` → `DL_Share_<Dept>_RW`, and `Domain Users` → `DL_Share_Public_RW`

**AGDLP.** Accounts go into Global groups (by role), Global groups go into Domain Local
groups (by resource and access level), and Permissions go only to the Domain Local groups.
A new Finance hire only needs to be added to `GG_Finance`, and they get every resource
Finance has access to. Folder ACLs never change for onboarding or offboarding.

**NTFS vs. share permissions.** Share permissions are set to Authenticated Users: Full
Control, and NTFS does the actual access control. When both apply, the most restrictive
wins, so managing permissions in only one place avoids confusing "why can't they write"
tickets.

**Inheritance from C:\ removed.** By default `C:\` grants `BUILTIN\Users` read access, which
flows down to anything created under it. Without breaking inheritance, every domain user
could read every department's folder.

**Departments root folder.** Domain Users get Read & Execute on *this folder only*, so they can
open the share and list it. Access-based enumeration then hides the subfolders each user
can't read.

**Test:** signed in as `kosei` (Finance), S: showed only the `Finance` folder.
`\\AD-DC01\Departments\HR` returned access denied.

### GPO: `U - Drive Maps` (GUI)

Linked to `HomeLab\Users`. Configured under User Configuration → Preferences → Windows Settings
→ Drive Maps:

| Drive | Location | Action |
|---|---|---|
| S: | `\\AD-DC01\Departments` | Update |
| P: | `\\AD-DC01\Public` | Update |

- **Update** rather than Create, so the mapping is fixed if a user changes it.
- Drive maps apply at **logon**, so testing needs `gpupdate /force` plus signing out and back in.
- One S: drive for everyone works because access-based enumeration shows each user only their
  own department. The alternative is one drive map per department with item-level targeting
  by security group.

### GPO: `U - Standard User Restrictions` (PowerShell)

Built with `scripts/group-policy/New-StandardUserRestrictionsGPO.ps1`, linked to `HomeLab\Users`:

| Policy | Registry value |
|---|---|
| Prohibit access to Control Panel and PC settings | `HKCU\...\Policies\Explorer\NoControlPanel = 1` |
| Prevent access to the command prompt | `HKCU\Software\Policies\Microsoft\Windows\System\DisableCMD = 2` |

- `DisableCMD = 2` blocks interactive cmd but still allows batch-file logon scripts.
  `1` would block those too.
- Administrative Templates settings are just registry values, which is why
  `Set-GPRegistryValue` can set them without the GUI.

**IT exemption with security filtering.** `GG_IT` has **Deny** on the *Apply Group Policy*
permission, so IT staff don't get the restrictions even though their accounts are in an OU where
the GPO is linked. Deny always wins over Allow.

`Set-GPPermission` can only grant permissions, so the script writes the Deny directly to the GPO
object's ACL in AD (`CN={GUID},CN=Policies,CN=System,...`) using the Apply Group Policy
extended right (`edacfd8f-ffb3-11d1-b41d-00a0c968f939`). That's what GPMC's Delegation →
Advanced does behind the scenes.

**Test:** `kosei` was blocked from Control Panel and cmd. For `malvarez` (IT), `gpresult /r` listed
the GPO under "not applied" with the reason **Denied (Security)**.

### Useful commands

```powershell
Get-SmbShare Departments, Public | Format-Table Name, Path, FolderEnumerationMode
(Get-Acl C:\Shares\Departments\Finance).Access | Format-Table IdentityReference, FileSystemRights, IsInherited
Get-GPPermission -Name 'U - Standard User Restrictions' -All | Format-Table Trustee, Permission, Denied
Get-GPOReport -Name 'U - Standard User Restrictions' -ReportType Html -Path $env:USERPROFILE\Desktop\gpo-report.html
gpresult /r          # on the client: which GPOs applied and which were filtered out
```
