# 0002. Zones and trust boundaries

- Status: proposed
- Date: 2026-11-21

## Context

Today everything runs on one tailnet-only host. The target adds public share links (Immich albums,
a status page), a second site (Hetzner) and a home box that stays. Publishing anything from the host
that holds all user data would undo the tailnet-only property the lab was built around.

## Decision

Six zones, each a Tailscale tag (except admin devices, which are users' devices):

| Zone | Host(s) | Inbound | Data at rest |
|---|---|---|---|
| admin | Mac, iPhone | – | device data |
| core (`tag:core`) | core01 | tailnet only | all user data |
| dmz (`tag:dmz`) | dmz01 | internet 443; Hetzner Cloud Firewall allows nothing else | none (configuration, caches) |
| backup | Storage Box, home copy | push-only | encrypted borg repositories |
| staging (`tag:staging`) | testnixos | tailnet only | test data only |
| egress (`tag:egress`) | egress01 | tailnet only (exit node for admin devices) | none; no traffic logs ([ADR 0013](0013-private-egress.md)) |

- **Boundary = WireGuard identity**, not network position. Hetzner's private network is not used for
  trust; services authenticate peers by tailnet identity and the policy file (ADR 0003).
- **dmz01 holds no user data.** Its services are reverse proxies to narrow, read-only endpoints on core
  (first: `immich-public-proxy` for shared albums), plus the status page and ntfy.
- **dmz → core** is allowed only to the named ports a DMZ service needs; **core → dmz** only for
  monitoring and deploys. dmz01 cannot reach staging or admin devices.
- **Home**: no port forwards; testnixos only dials out.
- **Tailscale's WireGuard port** (UDP 41641) is open inbound on the Hetzner hosts: without it, peers
  behind mobile CGNAT fall back to slow DERP relays. It carries only authenticated WireGuard, no service.
- No dedicated bastion: Tailscale + FIDO2 OpenSSH is the access path (ADR 0007).

## Options considered

| Option | For | Against |
|---|---|---|
| One VPS, public services on it directly | cheapest | a bug in a public service reaches all user data |
| **Separate DMZ host** (chosen) | blast radius of the public side is one small host without data | second host to patch (~€5.50/month) |
| Cloudflare Tunnel / Tailscale Funnel for public links | no public IP | a third party terminates TLS (Cloudflare) or the public path ends on core itself (Funnel) |
| Hetzner private network as internal boundary | no Tailscale dependency between servers | unencrypted, provider-trusted; would be a second, weaker access path |

## Consequences

- Public features need a DMZ design first (what endpoint, read-only, rate limits); this is the price.
- A Tailscale outage blocks admin access to core: the Hetzner console is the break-glass path,
  documented in the runbook (ADR 0007).

## Verification

- Tailscale policy tests (ADR 0003): `tag:dmz` reaches only the listed ports on `tag:core`.
- Smoke on dmz01: no listener except 443 (+ tailnet); `nmap` from the outside in the smoke runbook.
- Eval test: dmz01's configuration contains no Postgres, no service state paths in `homelab.backup`.
