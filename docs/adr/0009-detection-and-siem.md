# 0009. Detection: auditd + Loki, CrowdSec, IDS and SIEM as lab phases

- Status: proposed (open: Wazuh phase)
- Date: 2026-11-21

## Context

Prevention is layered (CLAUDE.md "Network policy"), detection is absent: nobody would notice an SSH
login from an unknown device, a new setuid file or a burst of failed logins. The user works in IT
security and wants hands-on practice with detection engineering, without starving the services.

## Decision

1. **Baseline (W9)**: `security.auditd` with a small, explicit rule set (exec by root, changes under
   `/etc`, `/var/lib/*/secrets`, `/run/agenix`, setuid, kernel module loads); journald + audit → Loki
   (ADR 0004) with a separate, longer-retention security stream; Loki alert rules → `#security`
   (SSH login, sudo, new systemd unit, Pocket ID admin actions, failed-auth bursts from Caddy logs).
2. **Edge (W10)**: CrowdSec on dmz01 reading Caddy logs, bouncer in nftables; decisions → `#security`.
3. **IDS exercise (W11+)**: Suricata on dmz01 (ET Open rules), alerts as EVE JSON → Loki.
4. **SIEM lab phase (after W10, optional)**: Wazuh manager on testnixos for a few weeks, agents on
   core01/dmz01: FIM, rootcheck, CIS/SCA scans; compared against the Loki rules, then kept or dropped.
5. Detection rules are code: Loki rules with tests; Sigma rules where a converter exists.

## Options considered

| Option | RAM (rough) | For | Against |
|---|---|---|---|
| **Loki rules + auditd** (baseline) | reuses ADR 0004 | small, transparent, rules as code | no correlation UI |
| Wazuh | 4–8 GB (indexer) | the common open-source SIEM/XDR, FIM, compliance scans | too heavy for core01 next to the services |
| Elastic / OpenSearch Security | 4 GB+ | industry stack | same weight issue |
| Falco | small | runtime detection for containers/syscalls | rules aimed at Kubernetes, fewer for plain hosts |

## Consequences

- Audit logs are sensitive: the security stream is readable only by the admin group in Grafana.
- Every new alert rule needs a test event (a smoke step that triggers it), or it rots silently.

## Verification

Smoke triggers each security rule once (test SSH login, `sudo true`, a dummy unit) and checks it arrives
in `#security`; a quarterly purple-team drill from the runbook.
