# 0010. Host hardening: exposure checks, Secure Boot, disk encryption, impermanence

- Status: proposed (open: timing of impermanence, LUKS on the VPS)
- Date: 2026-11-21

## Context

Units are hardened case by case (isolation.nix, egress filters), the disk at home is not encrypted
(Synapse holds all bridged chat history in plaintext on a laptop), there is no firewall beyond what
NixOS's default and Caddy's unit filter do, and nobody knows which state on disk is actually needed
(the backup list is maintained by hand per module).

## Decision

- **Exposure score as a check**: `systemd-analyze security` per service unit, with a threshold per unit
  recorded in the module (`homelab.<x>.maxExposure`) and checked in a VM test; new units start strict.
- **Firewall**: nftables with default deny in and out on every host; per-unit egress stays in systemd.
- **Kernel**: sysctls (kptr_restrict, dmesg_restrict, unprivileged BPF off, ptrace scope), module
  blacklist (existing for radios), lockdown where Secure Boot is on.
- **Home (testnixos)**: Secure Boot with lanzaboote and LUKS2 bound to the TPM (systemd-cryptenroll,
  PCR 7 + PIN), recovery key on paper. Needs a reinstall (snapshot + restore drill).
- **VPS**: LUKS2 with remote unlock. Options: initrd SSH (manual unlock after each reboot) or Tang
  (clevis) on testnixos, so core01 unlocks automatically only while the home box answers over the
  tailnet. It protects provider-side disk snapshots and decommissioned disks, not a running host
  (the provider can read RAM: accepted residual risk).
- **Impermanence** (root on tmpfs, "erase your darlings"): every persisted path is declared, which makes
  the backup list provable (eval test: every persisted service path is in `homelab.backup.paths` or
  marked as cache). Built into the new VPS hosts from the first install (W10), not retrofitted on
  testnixos.
- **Scans**: Lynis and the Wazuh SCA (ADR 0009) as periodic reports, not gates.

## Options considered

| Option | For | Against |
|---|---|---|
| **Gradual, checked hardening** (chosen) | every step measured, no big-bang | slower |
| A hardened profile wholesale (`nixos/modules/profiles/hardened.nix`) | one line | breaks things opaquely (hardened malloc, kernel), hard to attribute |
| No disk encryption on the VPS | simpler reboots | disk snapshots and returned disks expose plaintext |

## Consequences

- A reinstall of testnixos (Secure Boot + LUKS) is a planned outage with a restore drill: good practice
  for W10, which reinstalls anyway.
- Tang adds a dependency of prod on home; initrd SSH as a fallback covers home being down.

## Verification

VM test: exposure thresholds; eval test: nftables rules default deny, impermanence ↔ backup paths;
`bootctl status` / `sbctl verify` in smoke on Secure Boot hosts.
