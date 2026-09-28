# homelab-iac / ansible

Config management layer for the homelab, sitting alongside `terraform/` in
the same repo. Terraform provisions; Ansible configures.

## Structure

- `inventory/hosts.yml` — static inventory. Starts with just the ENVY
  laptop (local connection). Windows hosts (AD-DC01, client) are stubbed
  out, commented, for once WinRM is set up.
- `roles/common/` — baseline config: packages, timezone, unattended
  upgrades, ufw. Safe to run against ENVY right now.
- `playbooks/site.yml` — master playbook, applies `common` to the `linux`
  group.

## Usage

```bash
cd ansible
ansible-playbook playbooks/site.yml --check   # dry run first
ansible-playbook playbooks/site.yml           # apply
```

## Next steps

- Add a `docker` role (install Docker, add user to docker group) since
  ENVY is already running Docker manually.
- Once Proxmox is live, replace the static inventory with the
  `community.general.proxmox` dynamic inventory plugin.
- Once WinRM is configured on AD-DC01/client, uncomment the `windows`
  group in inventory and add a role for baseline Windows config.
- Move secrets (WinRM creds, any API tokens) into `ansible-vault` before
  this repo goes public.
