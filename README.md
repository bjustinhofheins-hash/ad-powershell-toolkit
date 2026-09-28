# ad-powershell-toolkit

PowerShell scripts and documentation for an Active Directory homelab, built to practice
real-world AD administration: account lifecycle, OU design, file shares with AGDLP,
Group Policy, and helpdesk troubleshooting.

Every script is idempotent where it makes sense, supports `-WhatIf`, and logs what it does.

## Lab environment

| Component | Details |
|---|---|
| Host | Ubuntu laptop, VirtualBox |
| Domain controller | `AD-DC01`, Windows Server 2022 Standard (Desktop Experience), `192.168.56.10` |
| Client | Windows 11, domain-joined, `192.168.56.20` |
| Domain | `homelab.local` (new forest) |
| Network | VirtualBox host-only, `192.168.56.0/24` |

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

| GPO | Linked to | What it does |
|---|---|---|
| Default Domain Policy | `homelab.local` | 12-character minimum, 24-password history, 365-day max age, lockout after 5 failed attempts for 15 minutes |
| `PSO_IT_Staff` (fine-grained policy) | `GG_IT` | Stricter for IT: 16-character minimum, lockout after 3 failed attempts for 30 minutes |
| `U - Drive Maps` | `HomeLab\Users` | S: → `\\AD-DC01\Departments`, P: → `\\AD-DC01\Public` (Group Policy Preferences, action: Update) |
| `U - Standard User Restrictions` | `HomeLab\Users` | Blocks Control Panel/Settings and the command prompt (logon scripts still allowed). IT exempted with **Deny: Apply Group Policy** on `GG_IT`. |

The domain password policy only takes effect from a GPO linked at the domain root. Group
exceptions are done with fine-grained password policies, not OU-linked GPOs.

## Scripts

| Script | Purpose |
|---|---|
| [`scripts/setup/New-LabOUStructure.ps1`](scripts/setup/New-LabOUStructure.ps1) | Builds the OU tree and department security groups. Optionally redirects new computer joins to `Workstations`. |
| [`scripts/setup/New-DepartmentShares.ps1`](scripts/setup/New-DepartmentShares.ps1) | Builds the department and public shares: folders, `DL_Share_*` groups, `GG` → `DL` nesting, NTFS permissions, and access-based enumeration. |
| [`scripts/user-management/New-BulkUsers.ps1`](scripts/user-management/New-BulkUsers.ps1) | Onboarding: provisions users from a CSV with unique usernames, random temp passwords, forced change at first logon, and department group membership. |
| [`scripts/user-management/Disable-DepartedUser.ps1`](scripts/user-management/Disable-DepartedUser.ps1) | Offboarding: snapshots groups for rollback, disables, scrambles the password, strips groups, stamps the ticket, and moves to `Disabled Users`. Refuses privileged accounts without `-Force`. |
| [`scripts/group-policy/New-StandardUserRestrictionsGPO.ps1`](scripts/group-policy/New-StandardUserRestrictionsGPO.ps1) | Creates, configures, and links the standard-user restrictions GPO, then exempts IT with a Deny on Apply Group Policy. |
| [`scripts/helpdesk/Get-AccountLockoutInfo.ps1`](scripts/helpdesk/Get-AccountLockoutInfo.ps1) | Lockout troubleshooting: shows locked accounts, the applied password policy, and the source computer from Event 4740 on the PDC emulator. Flags repeat lockouts from one machine. Optional `-Unlock`. |

### Usage

Run on the domain controller (or any machine with RSAT) as a Domain Admin:

```powershell
# 1. Build the structure and shares
.\scripts\setup\New-LabOUStructure.ps1 -RedirectDefaultComputers
.\scripts\setup\New-DepartmentShares.ps1

# 2. Onboard users
.\scripts\user-management\New-BulkUsers.ps1 -CsvPath .\data\sample-users.csv

# 3. Group Policy
.\scripts\group-policy\New-StandardUserRestrictionsGPO.ps1

# 4. Day-to-day
.\scripts\helpdesk\Get-AccountLockoutInfo.ps1 -Identity kosei -Unlock
.\scripts\user-management\Disable-DepartedUser.ps1 -Identity jhayes -Reason "TICKET-1042 resigned"
```

Add `-WhatIf` to any of these to preview first. The input CSV needs `FirstName`, `LastName`,
and `Department` columns (`Title` is optional). See [`data/sample-users.csv`](data/sample-users.csv).

## Design decisions

- **`-WhatIf` on everything.** Every change goes through `ShouldProcess`, so any run can be previewed first.
- **Idempotent.** Re-running a script skips objects that already exist instead of erroring or duplicating them.
- **Credentials stay out of the repo.** Temp passwords are written only to the admin's Desktop on the DC. Offboarding sets a random password that is never displayed or saved.
- **Disable, don't delete.** Offboarded accounts keep their SID and history for audits. The group snapshot CSV makes a mistaken offboarding reversible.
- **Well-known SIDs over names.** Privileged groups, SYSTEM, Administrators, and Domain Users are identified by SID, so the scripts work regardless of OS language or renamed groups.
- **AGDLP for every resource.** Access follows group membership; folder permissions never reference users.
- **Logging.** Every action is written to a timestamped log under `C:\Logs\`.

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
- [ ] Break/fix scenarios: trust relationship failures, DNS, time skew
- [ ] Parameterized DC promotion script
- [ ] Second DC for replication and FSMO practice
