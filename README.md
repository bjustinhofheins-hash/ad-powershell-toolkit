# ad-powershell-toolkit

PowerShell scripts and documentation for an Active Directory homelab, built to practice
real-world AD administration: account lifecycle, OU design, file shares with AGDLP,
Group Policy, and helpdesk troubleshooting.

Every script is idempotent where it makes sense, supports `-WhatIf`, and logs what it does.
The entire domain can be **rebuilt from this repo and verified against a snapshot of the original**
(see [Rebuilding the lab from scratch](#rebuilding-the-lab-from-scratch)).

## Lab environment

| Component | Details |
|---|---|
| Hypervisor | Proxmox VE 9 on an HP ENVY desktop (i5-7400, 12 GB RAM). VM disks on a 128 GB SSD (`local-lvm`) and a 1 TB HDD (`vmdata`, LVM-thin). |
| Domain controller | `AD-DC01` (VM 110), Windows Server 2022 Standard (Desktop Experience), `192.168.56.10`, 2 vCPU / 4 GB |
| Client | `WIN11-CL01` (VM 120), Windows 11 Enterprise, domain-joined, `192.168.56.20`, UEFI + vTPM 2.0 |
| Domain | `homelab.local` (new forest, Windows Server 2016 functional level) |
| Network | `vmbr1`, a Proxmox bridge with **no physical port**: `192.168.56.0/24` is isolated from the home LAN and the internet. The host is `192.168.56.1` with IP forwarding off. |
| Time | Proxmox (chrony, `allow 192.168.56.0/24`) → `AD-DC01` (PDC emulator) → domain members |
| Admin access | RDP through an SSH tunnel via the Proxmox host; the QEMU guest agent for scripted checks |

The lab was first built on VirtualBox and then rebuilt on Proxmox entirely from this repo.
Build history, problems hit, and fixes are in [`docs/lab-notes.md`](docs/lab-notes.md).

## OU design

```
homelab.local
└── HomeLab
    ├── Users
    │   ├── IT
    │   ├── HR
    │   ├── Finance
    │   ├── Sales
    │   └── Operations
    ├── Computers
    │   ├── Workstations   ← default location for new domain joins (redircmp)
    │   └── Servers
    ├── Groups             ← GG_<Dept> (global, by role) and DL_Share_* (domain local, by resource)
    ├── Service Accounts
    └── Disabled Users     ← offboarded accounts awaiting deletion
```

Everything lives under a single `HomeLab` OU instead of the built-in `CN=Users` and
`CN=Computers` containers, because Group Policy can't be linked to containers, only to
OUs and above. Users are split by department so policies and delegation can target
each one separately.

## File shares (AGDLP)

```
kosei ──member of──> GG_Finance ──member of──> DL_Share_Finance_RW ──Modify──> C:\Shares\Departments\Finance
(Account)            (Global)                  (Domain Local)                  (Permission)
```

| Share | Path | Access |
|---|---|---|
| `\\AD-DC01\Departments` | `C:\Shares\Departments` | One folder per department. Access-based enumeration: users only see their own department's folder. |
| `\\AD-DC01\Public` | `C:\Shares\Public` | All domain users can read and write. |

- Permissions are only granted to `DL_Share_*` groups. Onboarding someone never requires touching a folder's ACL.
- Share permissions are wide open (Authenticated Users: Full Control). NTFS does the real access control, so there's one place to manage it.
- Inheritance from `C:\` is removed, because by default it gives `BUILTIN\Users` read access to everything.
- The shares are hosted on the DC as a lab shortcut. In production they'd live on a separate file server.

## Group Policy

| Policy | Applies to | What it does | Built by |
|---|---|---|---|
| Default Domain Policy | `homelab.local` | 12-character minimum, 24-password history, 365-day max age, 1-day min age, lockout after 5 failed attempts for 15 minutes | `Set-DomainPasswordPolicy.ps1` |
| `PSO_IT_Staff` (fine-grained policy) | `GG_IT` | Stricter for IT: 16-character minimum, 180-day max age, lockout after 3 failed attempts for 30 minutes | `New-ITStaffPasswordPolicy.ps1` |
| `U - Drive Mappings` | `HomeLab\Users` | S: → `\\AD-DC01\Departments`, P: → `\\AD-DC01\Public` (Group Policy Preferences, action: Update) | `New-DriveMappingsGPO.ps1` |
| `U - Standard User Restrictions` | `HomeLab\Users` | Blocks Control Panel/Settings and the command prompt (logon scripts still allowed). IT exempted with **Deny: Apply Group Policy** on `GG_IT`. | `New-StandardUserRestrictionsGPO.ps1` |

The domain password policy only takes effect from a GPO linked at the domain root. Group
exceptions are done with fine-grained password policies, not OU-linked GPOs.

## Scripts

| Script | Purpose |
|---|---|
| [`scripts/setup/Install-LabDomainController.ps1`](scripts/setup/Install-LabDomainController.ps1) | Preflight (name, static IP, DHCP off), installs AD DS/DNS/GPMC, prompts for the DSRM password (never logged), runs `Test-ADDSForestInstallation`, then promotes. Also makes NLA wait for the local DC and enables RDP. |
| [`scripts/setup/New-LabOUStructure.ps1`](scripts/setup/New-LabOUStructure.ps1) | Builds the OU tree and department security groups. Optionally redirects new computer joins to `Workstations`. |
| [`scripts/setup/New-DepartmentShares.ps1`](scripts/setup/New-DepartmentShares.ps1) | Builds the department and public shares: folders, `DL_Share_*` groups, `GG` → `DL` nesting, NTFS permissions, and access-based enumeration. |
| [`scripts/setup/Set-LabDomainDefaults.ps1`](scripts/setup/Set-LabDomainDefaults.ps1) | Post-promotion defaults: redirects new computers to `Workstations`, optionally moves existing ones out of `CN=Computers`, and points the PDC emulator at the lab NTP source. |
| [`scripts/setup/Test-LabAgainstSnapshot.ps1`](scripts/setup/Test-LabAgainstSnapshot.ps1) | Rebuilds the snapshot CSVs from the live domain and diffs them line by line against [`reference-snapshot/`](reference-snapshot/). Reports MATCH/DIFF per file and logs every differing row. |
| [`scripts/user-management/New-BulkUsers.ps1`](scripts/user-management/New-BulkUsers.ps1) | Onboarding: provisions users from a CSV with unique usernames, random temp passwords, forced change at first logon, and department group membership. |
| [`scripts/user-management/Disable-DepartedUser.ps1`](scripts/user-management/Disable-DepartedUser.ps1) | Offboarding: snapshots groups for rollback, disables, scrambles the password, strips groups, stamps the ticket, and moves to `Disabled Users`. Refuses privileged accounts without `-Force`. |
| [`scripts/group-policy/Set-DomainPasswordPolicy.ps1`](scripts/group-policy/Set-DomainPasswordPolicy.ps1) | Writes the password and lockout settings into the Default Domain Policy's `GptTmpl.inf` and bumps the GPO version, so the DCs apply them. |
| [`scripts/group-policy/New-ITStaffPasswordPolicy.ps1`](scripts/group-policy/New-ITStaffPasswordPolicy.ps1) | Creates or corrects `PSO_IT_Staff` and applies it to `GG_IT` (global security groups only). |
| [`scripts/group-policy/New-StandardUserRestrictionsGPO.ps1`](scripts/group-policy/New-StandardUserRestrictionsGPO.ps1) | Creates, configures, and links the standard-user restrictions GPO, then exempts IT with a Deny on Apply Group Policy. |
| [`scripts/group-policy/New-DriveMappingsGPO.ps1`](scripts/group-policy/New-DriveMappingsGPO.ps1) | Builds the drive-map GPO from code: writes the GPP `Drives.xml`, registers the Drive Maps client-side extension, bumps the version, and links it. |
| [`scripts/helpdesk/Get-AccountLockoutInfo.ps1`](scripts/helpdesk/Get-AccountLockoutInfo.ps1) | Lockout troubleshooting: shows locked accounts, the applied password policy, and the source computer from Event 4740 on the PDC emulator. Flags repeat lockouts from one machine. Optional `-Unlock`. |

Supporting data:

- [`data/sample-users.csv`](data/sample-users.csv): input for `New-BulkUsers.ps1` (`FirstName`, `LastName`, `Department`, optional `Title`).
- [`reference-snapshot/`](reference-snapshot/): OUs, users, groups and memberships, and both password policies, exported from the original VirtualBox DC before it was retired.
- [`gpo-backups/`](gpo-backups/): `Backup-GPO` exports of the original GPOs, plus `gpo-links.csv`. Kept as a fallback and reference; the rebuild creates every GPO from code instead.

## Rebuilding the lab from scratch

Starting from a fresh Windows Server 2022 install named `AD-DC01` with a static IP of
`192.168.56.10` (the promotion script checks both):

```powershell
Set-Location C:\Lab\ad-powershell-toolkit

# 1. Promote (prompts for the DSRM password, then reboots)
.\scripts\setup\Install-LabDomainController.ps1

# 2. After the reboot, as HOMELAB\Administrator
.\scripts\setup\New-LabOUStructure.ps1 -RedirectDefaultComputers
.\scripts\user-management\New-BulkUsers.ps1 -CsvPath .\data\sample-users.csv
.\scripts\group-policy\New-ITStaffPasswordPolicy.ps1
.\scripts\group-policy\Set-DomainPasswordPolicy.ps1
gpupdate /target:computer /force
.\scripts\setup\New-DepartmentShares.ps1
.\scripts\group-policy\New-StandardUserRestrictionsGPO.ps1
.\scripts\group-policy\New-DriveMappingsGPO.ps1
.\scripts\setup\Set-LabDomainDefaults.ps1 -MoveExistingComputers

# 3. Prove it matches the original
.\scripts\setup\Test-LabAgainstSnapshot.ps1
```

The reference snapshot was taken after `jhayes` had been offboarded, so a fresh build reports
two differences (jhayes enabled and in `GG_Sales`) until that is replayed:

```powershell
.\scripts\user-management\Disable-DepartedUser.ps1 -Identity jhayes -Reason "TICKET-1042 resigned"
```

After that, all five snapshot files match. The rebuild was also checked from a domain-joined
Windows 11 client: `gpresult` for a standard user (`kosei`) shows both user GPOs applied and the
full AGDLP chain (`GG_Finance` → `DL_Share_Finance_RW`), S: shows only the Finance folder, and an IT
user (`malvarez`) is held to the 16-character `PSO_IT_Staff` policy.

### Getting scripts onto the DC

The lab network has no internet and no shared folder, so changes travel like this:

1. Commit on the workstation, then `git archive` the commit. Only committed files ship, so
   temp-password CSVs or half-finished edits can't reach the DC by accident.
2. Copy the zip to the Proxmox host with `scp`.
3. On the host, start a temporary web server bound only to the isolated bridge, which shuts
   itself off after two minutes:
   `timeout 120 python3 -m http.server 8000 --bind 192.168.56.1 --directory /srv/labdrop`
4. The DC downloads it with `Invoke-WebRequest`, replaces `C:\Lab\ad-powershell-toolkit`, and runs
   `Unblock-File` on the scripts.

## Day-to-day usage

```powershell
.\scripts\helpdesk\Get-AccountLockoutInfo.ps1 -Identity kosei -Unlock
.\scripts\user-management\Disable-DepartedUser.ps1 -Identity jhayes -Reason "TICKET-1042 resigned"
```

Add `-WhatIf` to any script to preview it first.

## Design decisions

- **`-WhatIf` on everything.** Every change goes through `ShouldProcess`, so any run can be previewed first.
- **Idempotent.** Re-running a script skips objects and settings that are already correct instead of erroring, duplicating, or rewriting them.
- **Rebuildable and verifiable.** No setting exists only in a GUI. The domain is rebuilt from the repo and checked against a snapshot of the original, not assumed to be correct.
- **Policy is set where AD enforces it.** The domain password policy is written into the Default Domain Policy GPO, not set with `Set-ADDefaultDomainPasswordPolicy`. DCs re-apply that GPO on every security refresh, which would revert a direct change to the domain object.
- **Credentials stay out of the repo.** Temp passwords are written only to the admin's Desktop on the DC. The DSRM password is prompted for and never logged. Offboarding sets a random password that is never displayed or saved.
- **Disable, don't delete.** Offboarded accounts keep their SID and history for audits. The group snapshot CSV makes a mistaken offboarding reversible.
- **Well-known SIDs over names.** Privileged groups, SYSTEM, Administrators, and Domain Users are identified by SID, so the scripts work regardless of OS language or renamed groups.
- **AGDLP for every resource.** Access follows group membership; folder permissions never reference users.
- **An isolated lab network.** The lab bridge has no uplink, so the lab can't leak onto the home network, and it is reached only through the hypervisor.
- **Logging.** Every action is written to a timestamped log under `C:\Logs\`.

## Commit safety (secrets)

Secrets never go in this repo. Two layers enforce that:

- **`.gitignore`** blocks secret files: the temp-password output CSVs (`new-users-*.csv`, `*-passwords*.csv`), `*.log`, plus `.env*` (except `.env.example`), `*.pem`, `*.key`, `secrets/` and `kubeconfig`.
- **A [gitleaks](https://github.com/gitleaks/gitleaks) pre-commit hook** (`.githooks/pre-commit`) scans the staged changes on every commit and blocks the commit if anything looks like a secret: an API token, a private key, a password in a script. Its output is redacted, so the value is never printed.

Passwords are never stored in the repo: temp passwords are written only to the admin's Desktop on the DC, and the DSRM password is prompted for at run time.

### Setup on a new clone

Git doesn't run hooks from a fresh clone automatically. Turn it on once per clone:

```bash
git config core.hooksPath .githooks
```

The hook needs `gitleaks` on your `PATH` (or in `~/.local/bin`). If gitleaks is missing, the hook refuses to commit instead of letting the commit through unchecked.

### When the hook blocks a commit

- **A real secret:** take it out of the file, move it where it belongs (see above), re-stage and commit again. If it was ever committed or pushed before, rotate it: assume it's exposed.
- **A false positive:** add a `gitleaks:allow` comment on that line, or skip the check once with `git commit --no-verify`.

To scan the full history at any time:

```bash
gitleaks git . --redact
```

## Roadmap

- [x] Domain controller (`homelab.local`)
- [x] Windows 11 client joined to the domain
- [x] OU structure and department groups
- [x] Bulk user onboarding from CSV
- [x] User offboarding with rollback snapshot
- [x] Password and lockout policy, plus a fine-grained policy for IT
- [x] Account lockout troubleshooting tool (Event 4740)
- [x] File shares with AGDLP and access-based enumeration
- [x] GPOs: mapped drives, standard-user restrictions with IT exempted
- [x] Parameterized DC promotion script
- [x] Migrated from VirtualBox to Proxmox by rebuilding from code, verified against a snapshot
- [ ] Provision the lab VMs with Terraform (Proxmox provider)
- [ ] Break/fix scenarios: trust relationship failures, DNS, time skew
- [ ] Second DC for replication and FSMO practice
