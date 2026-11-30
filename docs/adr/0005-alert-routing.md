# 0005. Alert routing: Matrix space Homelab, ntfy, dead-man's switch

- Status: proposed
- Date: 2026-11-21

## Context

`homelab.alerts` posts every failed unit to one room, `#alerts`. With more hosts and Alertmanager
(ADR 0004), one room becomes noise, and false alerts on planned stops (Immich, Hermes) already erode
trust. The stack plan's D3 chose Matrix over ntfy to avoid another egress exception; that holds for
routine alerts, but an alert path that runs through Synapse cannot report Synapse's or core01's death.

## Decision

A Matrix space **Homelab** with rooms by audience and severity:

| Room | Content | Push |
|---|---|---|
| `#srv-core01`, `#srv-dmz01`, `#srv-testnixos` | critical alerts of that host (unit failed, disk, memory, cert expiry < 14 d) | yes |
| `#backups` | backup runs, `borg check`, restore tests | failures only |
| `#security` | SSH/sudo logins, CrowdSec decisions, new CVEs in the closure, policy changes | yes |
| `#deploys` | switches, CI results, generation ↔ commit | no |
| `#digest` | warnings, a daily summary (later written by Hermes) | no |

- **Second channel for critical alerts: ntfy** on dmz01 (outside core's failure domain), subscribed on
  the iPhone. Instant iOS push needs an upstream relay (`upstream-base-url` = ntfy.sh, which receives
  only a message ID poll request, not the content): a named egress exception for ntfy, on dmz01 only.
  Until dmz01 exists (W10) there is no host outside core's failure domain, so in W8–W9 the
  dead-man's switch below is the only independent path; ntfy is not run on testnixos meanwhile.
- **Dead-man's switch**: Alertmanager sends a permanent `Watchdog` alert to an external check
  (healthchecks.io or a self-hosted one on the other site); silence for 15 min = page through the
  external service's own push/mail.
- Alertmanager groups, deduplicates and inhibits (a host down suppresses its unit alerts); silences
  for planned maintenance are set by `just switch`/`just test` (fixes the false stop alerts).
- The existing `alert@` unit stays as the floor: it needs no Prometheus, only Synapse.

## Options considered

| Option | For | Against |
|---|---|---|
| One `#alerts` room (today) | simple | noise, no per-host view, dies with Synapse |
| **Matrix space + ntfy + dead-man's switch** (chosen) | per-host signal, independent second path, external check of the whole chain | ntfy egress exception, one external free service |
| Email | universal | mail is with a provider (ADR 0011); credentials on servers; slow |
| Signal via signal-cli | strong push | one more phone-number identity on a server; fragile |

## Consequences

- Bots: one Matrix bot user for Alertmanager (`matrix-alertmanager` receiver or Hermes), with its own
  access token in agenix; rooms created by a setup unit (idempotent), not by hand.
- A noisy alert is a bug: it gets fixed or downgraded to `#digest`, not muted forever.

## Verification

VM test: Alertmanager → fake Synapse receives the alert in the right room; smoke: a test alert per
route end to end (with a silence on the phone push); the external check shows green.
