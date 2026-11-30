# Architecture decision records

One file per decision, numbered `NNNN-<topic>.md`, never renumbered. Format and process:
[ADR 0001](0001-record-architecture-decisions.md). The overview they belong to is
[docs/architecture.md](../architecture.md).

Status: `proposed` (draft, open for the user) → `accepted` (a brief may build on it) →
`superseded by NNNN` or `rejected`. Only the user moves an ADR to `accepted` or `rejected`.

| ADR | Decision | Status |
|---|---|---|
| [0001](0001-record-architecture-decisions.md) | Record architecture decisions as ADRs | accepted |
| [0002](0002-zones-and-trust-boundaries.md) | Zones and trust boundaries (admin, core, DMZ, backup, staging) | proposed |
| [0003](0003-tailnet-policy-as-code.md) | Tailnet policy as code, with tests | proposed |
| [0004](0004-observability-stack.md) | Observability stack: Prometheus, Loki, Grafana | proposed |
| [0005](0005-alert-routing.md) | Alert routing: Matrix space Homelab, ntfy, dead-man's switch | proposed |
| [0006](0006-backup-3-2-1-1-0.md) | Backups: 3-2-1-1-0 with Storage Box and an append-only home copy | proposed |
| [0007](0007-hardware-backed-identity.md) | Hardware-backed identity: YubiKeys, no recovery loops | proposed |
| [0008](0008-supply-chain-and-ci.md) | Supply chain and CI: Forgejo primary, pipeline, build from source in levels | proposed |
| [0009](0009-detection-and-siem.md) | Detection: auditd + Loki, CrowdSec, IDS and SIEM as lab phases | proposed |
| [0010](0010-host-hardening.md) | Host hardening: exposure checks, Secure Boot, disk encryption, impermanence | proposed |
| [0011](0011-mail-with-a-provider.md) | Mail with a privacy-focused provider, not self-hosted | accepted (R1) |
| [0012](0012-vaultwarden.md) | Vaultwarden as the password manager, with loop rules | proposed |
| [0013](0013-private-egress.md) | Private egress: Mullvad behind an own Tailscale exit node | proposed |

## Template

```markdown
# NNNN. <Decision as a short phrase>

- Status: proposed | accepted | superseded by NNNN | rejected
- Date: YYYY-MM-DD (and the date of each status change)

## Context
What forces the decision: requirements, constraints, what the lab measured.

## Decision
What we do, stated so a brief can be written from it.

## Options considered
| Option | For | Against |

## Consequences
What becomes easier or harder; new exceptions, costs, follow-up work.

## Verification
Which test, check or smoke section proves the decision holds.
```
