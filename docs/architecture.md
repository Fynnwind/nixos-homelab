# Target architecture (R2 draft)

Status: **draft for discussion** (R2, 2026-11-21). It describes where the lab is heading, not what runs
today; what runs today is tracked with the hosts (private); the service plan is the [stack plan](stack.md).
Every choice here that is not yet settled has an ADR in [`adr/`](adr/README.md) with status `proposed`;
a session brief is written only once its ADRs are `accepted`.

Learning goal (user, 2026-11-21): every layer should be built the way it would be in a professional
environment, just smaller, even where that is more than a homelab strictly needs. Where a measure is
overkill, this document says so; doing it anyway is a deliberate choice.

## 1. Principles

1. **Default deny at every boundary**: network (tailnet ACLs, cloud firewall, nftables), process
   (per-unit egress filters, `IPAddressDeny=any`), identity (groups per app). Every exception is named,
   has an owner module and is checked by a test.
2. **Defence in depth**: no single control carries a security property alone. The tailnet-only rule
   already holds this way (Synapse config, listeners, unit filters, Caddy on tailscale0, smoke, VM test).
3. **Everything as code, everything tested**: hosts, tailnet policy, dashboards, alert rules and
   runbooks live in this repo and pass the [test pyramid](../CLAUDE.md) before they reach a host.
4. **Lab before prod**: testnixos proves each piece (L1–L4 plus measurements) before it runs on the
   target hosts. After the move, testnixos stays the staging host.
5. **No recovery loops**: the way back in never depends on the stack being up (identity, §5).
6. **Assume breach of the exposed parts**: the DMZ host is built as if it will be compromised; the
   backup copies are built so a compromised server cannot destroy them.

## 2. Zones and topology

```
                                Internet
             ┌─────────────────────┴──────────────────────┐
   Hetzner Cloud Firewall (default deny in)      Home router (no port forwards)
     │                     │                               │
 dmz01 (CX23)         core01 (CX43, + volume)        testnixos (home)
 public :443 only     tailnet only, nothing public   staging; append-only backup copy;
 share links, status  all services, Postgres,        watches prod from outside
 page, ntfy           Matrix, Pocket ID, Forgejo     (blackbox probes)
     │                     │                               │
     └──────────── Tailscale: policy as code, tags, default deny ───────────┘
                           │
          Admin devices: Mac, iPhone (+ 2 YubiKeys)       Storage Box (Helsinki)
                                                          ◄── borg from core01;
                                                          snapshots only via the Hetzner API
```

| Zone | Trust | Who may reach it | Holds |
|---|---|---|---|
| **Admin** | high | – | Mac, iPhone, YubiKeys, paper recovery sheet |
| **Core** (`tag:core`) | high | admin devices, only through the tailnet; dmz01 to named ports only | every service and all user data |
| **DMZ** (`tag:dmz`) | low: assume compromise | the internet on 443 | no user data at rest; reverse proxies, status page, ntfy |
| **Backup** | isolated | push-only from core; nothing can delete | Storage Box with snapshots, append-only copy at home |
| **Staging/lab** (`tag:staging`) | medium | admin devices | testnixos: next generation of every module, test data only |
| **Egress** (`tag:egress`) | medium: sees traffic metadata, holds nothing | admin devices, as exit node | egress01: Tailscale exit node into Mullvad, Unbound for the tailnet ([ADR 0013](adr/0013-private-egress.md)) |

The phones and Macs keep **Tailscale as their only VPN** (iOS allows one); Mullvad sits behind an own
exit node on egress01, so private browsing and the tailnet work at the same time
([ADR 0013](adr/0013-private-egress.md)).

- **The boundary is WireGuard (Tailscale), not Hetzner's private network.** The private network is
  unencrypted and shared trust with the provider's fabric, so no service trusts a peer because of its
  address there. [ADR 0002](adr/0002-zones-and-trust-boundaries.md).
- **The tailnet policy is code** in this repo, with Tailscale's own policy `tests` as a check.
  [ADR 0003](adr/0003-tailnet-policy-as-code.md).
- **No dedicated bastion host**: Tailscale plus OpenSSH with FIDO2 keys already is the access layer; a
  jump VM would add a hop, not a control. The professional step beyond that is short-lived SSH
  certificates (step-ca), listed in [ADR 0007](adr/0007-hardware-backed-identity.md).
- **Home stays dark**: no port forwards; the home box only dials out.

## 3. Data flows (what crosses which boundary)

| Flow | From → to | Channel | Control |
|---|---|---|---|
| Daily use (apps, CalDAV, git) | admin devices → core01 Caddy | tailnet, 443 | ACL `tag:admin → tag:core:443,22`; Pocket ID per app |
| Public share links (Immich albums) | internet → dmz01 → core01 | 443, then tailnet | dmz01 runs `immich-public-proxy` (read-only share API); ACL `tag:dmz → tag:core:<share port>` only |
| Alerts | core01, dmz01, testnixos → Matrix + ntfy | tailnet | Alertmanager; ntfy on dmz01 outside core's failure domain ([ADR 0005](adr/0005-alert-routing.md)) |
| Metrics, logs | every host → monitoring | tailnet | pull (Prometheus) or push (Alloy) on the tailnet only |
| Backups | core01 → Storage Box; core01 → testnixos | SSH (23) / tailnet | append-only on the receiving side ([ADR 0006](adr/0006-backup-3-2-1-1-0.md)) |
| Deploys | CI → hosts | tailnet SSH | only the protected-branch deploy job holds deploy keys ([ADR 0008](adr/0008-supply-chain-and-ci.md)) |
| Necessary egress | bridges, Hermes, ACME, push gateways, Forgejo mirrors | internet | per-unit filters and allowlisting proxies (existing, CLAUDE.md "Network policy") |

## 4. Observability

- **Stack**: Prometheus + Alertmanager for metrics, Loki (fed by Grafana Alloy from journald) for logs,
  Grafana with Pocket ID login for dashboards. On the iPhone, Grafana runs as a home-screen web app.
  Alternatives and the choice: [ADR 0004](adr/0004-observability-stack.md).
- **Sources**: node and systemd exporters, Postgres, Caddy metrics, borg (last success, size), blackbox
  probes (HTTPS, certificate expiry, DNS, the tailnet names), smoke results as a metric.
- **Who watches the watchers**: testnixos and core01 probe each other; an external dead-man's switch
  (e.g. healthchecks.io) fires when the nightly backup or Alertmanager's heartbeat goes silent.
- **Alert routing**: a Matrix space **Homelab** with one room per server for critical alerts and topic
  rooms for the rest; critical alerts also go to ntfy, because an alert path through Synapse dies with
  Synapse. Rooms and severities: [ADR 0005](adr/0005-alert-routing.md).
- **Dashboards and alert rules are code** (provisioned from the repo), so a rebuilt monitoring host is
  identical, and rules get unit tests (`promtool test rules`).

## 5. Security layers

| Layer | Measures | Status |
|---|---|---|
| **Identity** | Pocket ID passkeys for apps; Vaultwarden for human secrets, 2FAS Auth for TOTP ([ADR 0012](adr/0012-vaultwarden.md)); two YubiKeys for FIDO2 SSH (`ed25519-sk`), `age-plugin-yubikey` as agenix recipient, `pam_u2f` for sudo on prod; TOTP seeds on the keys; paper break-glass; no-loop rule | [ADR 0007](adr/0007-hardware-backed-identity.md) |
| **Network** | tailnet ACLs + tests; cloud firewall; nftables default deny on each host; per-unit egress filters (existing); own resolver (AdGuard Home + Unbound, DNSSEC; stack plan §4) | [ADR 0002](adr/0002-zones-and-trust-boundaries.md), [0003](adr/0003-tailnet-policy-as-code.md) |
| **Host** | `systemd-analyze security` exposure per unit as a check; kernel sysctls and module blacklists; Secure Boot (lanzaboote) + LUKS with TPM at home; LUKS with initrd-SSH unlock on the VPS only if the threat model asks for it; impermanence (root on tmpfs) | [ADR 0010](adr/0010-host-hardening.md) |
| **Supply chain** | `flake.lock` and image digests (existing); Forgejo as primary with server-side branch protection; CI as the merge gate; own builds and binary cache, SBOMs, CVE scans, signed commits and provenance; step by step towards building from source | [ADR 0008](adr/0008-supply-chain-and-ci.md) |
| **Detection** | journald + auditd → Loki with alert rules (SSH logins, sudo, new units, failed auth bursts); CrowdSec on dmz01; Suricata on dmz01 as an IDS exercise; Wazuh as a separate lab phase | [ADR 0009](adr/0009-detection-and-siem.md) |
| **Backup** | 3-2-1-1-0: three copies, two media, one off-site, one immutable, zero errors in automated restore tests | [ADR 0006](adr/0006-backup-3-2-1-1-0.md) |
| **Process** | ADRs; this threat model; runbooks (incident, lost phone, lost YubiKey, host rebuild, break-glass); CI gate; staging before prod; a deploy tag per switch | [ADR 0001](adr/0001-record-architecture-decisions.md) |

## 6. Threat model (STRIDE-lite)

**Assets**, by damage if lost or leaked: chat history (Synapse, bridges), photos, notes and documents,
credentials and secrets (agenix keys, tokens, Pocket ID), the repo with its deploy capability.

| Threat | Example | Main controls |
|---|---|---|
| Opportunistic internet attacker | scans dmz01, exploits a proxy bug | only dmz01 is public; no user data at rest there; ACL limits it to one port on core; CrowdSec; fast patching via CI |
| Compromised dependency or image (supply chain) | a malicious npm package in a container, a poisoned upstream release | pinned digests, per-unit egress deny (a compromised service cannot phone home), SBOM + CVE scans, review of lock bumps, own builds ([ADR 0008](adr/0008-supply-chain-and-ci.md)) |
| Compromised service with legitimate egress | Hermes (LLM API), bridges | their own users, egress only where needed, no access to other services' state; candidates for microVMs (stack plan D2) |
| Stolen or lost device | phone, Mac, home laptop | passkeys and YubiKeys, phone wipe after 10 attempts, disk encryption at home ([ADR 0010](adr/0010-host-hardening.md)), revocable per-device tokens |
| Ransomware / an admin mistake | `rm -rf`, a compromised core deletes its backups | append-only and snapshot copies the server cannot delete; restore tests ([ADR 0006](adr/0006-backup-3-2-1-1-0.md)) |
| Provider or legal access | the VPS host reads disks or RAM | client-side encrypted backups (borg); optional LUKS; the private network is not trusted; accepted residual risk: a VPS host can read RAM |
| Lockout | Pocket ID or the tailnet down, lost YubiKey | no-loop rule, two keys, paper sheet, break-glass accounts ([ADR 0007](adr/0007-hardware-backed-identity.md)) |

**Out of scope for now**: targeted nation-state attackers, physical attacks on Hetzner, side channels.

## 7. Hosts, sizing and cost

| Host | Role | Size (from S15a/S16 measurements) | Cost / month (net, to verify) |
|---|---|---|---|
| core01 | every service | Hetzner CX43 (8 vCPU, 16 GB) + ~200 GB volume for photos | ~€16 + ~€11.50 |
| dmz01 | public edge | CX23 | ~€5.50 |
| Storage Box | off-site backup | BX11 (1 TB), snapshots on | €3.20 |
| egress01 | exit node into Mullvad, user DNS ([ADR 0013](adr/0013-private-egress.md)) | CX23 + Mullvad | ~€5.50 + €5 |
| testnixos | staging, home backup copy, probes, fallback exit node | existing | power only |
| builder (optional) | CI builds ([ADR 0008](adr/0008-supply-chain-and-ci.md)) | an hourly cloud server per pipeline, or a dedicated box | per use |

**About €47/month** with egress01 (€36 without) before the builder. Exact sizes come from the S16 capacity report.

## 8. Roadmap

The detailed, sequenced plan lives with the hosts (private). In short:

| Wave | Content | Where |
|---|---|---|
| **R2** | this document and the ADRs; the user accepts or changes each ADR | docs |
| **W8** | off-site backup; reliability backlog; Matrix under its own name (D1b); observability with the Matrix alert space; Forgejo as primary remote with a first CI pipeline (stages 1–2); then the S16 trial, measured by Prometheus | testnixos |
| **W9** | YubiKeys everywhere (SSH, agenix, sudo, signed commits); tailnet policy as code; nftables, exposure checks, auditd → Loki; Vaultwarden; own DNS; Secure Boot + LUKS at home | testnixos |
| **W10** | dmz01 + core01 via nixos-anywhere + disko; deploy pipeline staging → prod; data migration (full photo library, real data); testnixos becomes staging and the home backup copy | Hetzner |
| **W11+** | DevSecOps track (builder, own cache, SBOM/CVE gates, provenance, containers from source); detection lab; workstation VM | CI, testnixos |

## 9. Open decisions

| Decision | ADR | Recommendation |
|---|---|---|
| Prometheus + Loki or VictoriaMetrics + VictoriaLogs | [0004](adr/0004-observability-stack.md) | Prometheus + Loki (industry standard, learning value) |
| Where monitoring runs (core01, testnixos, own host) | [0004](adr/0004-observability-stack.md) | core01 for collection, cross-probes from testnixos |
| CI engine: Forgejo Actions, buildbot-nix or Hydra | [0008](adr/0008-supply-chain-and-ci.md) | Forgejo Actions first, buildbot-nix when builds get heavy |
| How far to build from source | [0008](adr/0008-supply-chain-and-ci.md) | levels 1–3 now, level 4 as an experiment |
| Wazuh lab phase or not | [0009](adr/0009-detection-and-siem.md) | yes, as a separate phase on testnixos after W10 |
| Impermanence and Secure Boot timing | [0010](adr/0010-host-hardening.md) | Secure Boot + LUKS in W9; impermanence on the new VPS hosts from day one |
| LUKS on the VPS | [0010](adr/0010-host-hardening.md) | yes, with initrd-SSH unlock: protects disk snapshots and decommissioned disks |
| Mullvad: Tailscale add-on now, own egress01 in W10, or add-on only | [0013](adr/0013-private-egress.md) | add-on now, egress01 in W10 |
