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
