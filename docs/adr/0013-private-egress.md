# 0013. Private egress: Mullvad behind an own Tailscale exit node

- Status: proposed
- Date: 2026-11-21

## Context

The user wants Mullvad (VPN and DNS) and sometimes Tor (Orbot) on the iPhone, next to Tailscale. iOS
runs **one VPN at a time**: Tailscale, Mullvad and Orbot each claim that slot, so today using one cuts
off the others, and switching to Mullvad drops the tailnet (no apps, no alerts, no sync). Proxy apps
(Shadowrocket and similar) use the same VPN slot, and Safari's HTTP proxy is per Wi-Fi network only,
so the conflict cannot be solved on the phone. It has to be solved behind one tunnel.

What each tool protects against, so the design does not promise more than it delivers:
- **VPN (Mullvad):** hides destinations from the carrier and public Wi-Fi, hides the user's IP and
  location from sites; shared exit IPs. No protection against browser fingerprinting or logged-in
  accounts.
- **Tor:** anonymity against the sites and the network, but only together with Tor Browser's
  anti-fingerprinting; iOS has no real Tor Browser (every browser is WebKit). Tor routed under Safari
  is not anonymity.
- **Own server as exit (Hetzner IP):** hides traffic from carrier and Wi-Fi, but the IP is registered to
  the user at Hetzner: sites see one stable datacenter IP tied to a real customer. Worse than a
  shared Mullvad IP for privacy, and datacenter IPs get CAPTCHAs and blocks.

## Decision

**The phone keeps Tailscale as its only VPN. Private browsing goes through an exit node that
forwards into Mullvad on the server side.**

```
iPhone/Mac ── Tailscale ──► egress node (Hetzner) ── netns "mullvad": wg-mullvad only ──► Mullvad ──► internet
                │                                     └─ Unbound (recursive, out via Mullvad)
                └──► core01 (tailnet services as before)
```

- **Egress node:** a second `tailscaled` instance (`tag:egress`, advertised as exit node) inside a
  network namespace whose **only** route is the Mullvad WireGuard interface. A kill switch by
  construction: if the tunnel is down there is no route, nothing leaks to the Hetzner IP. Same netns
  pattern as TaskTrove (only `lo`), with WireGuard moved into the namespace.
- **Where:** a small dedicated host `egress01` (CX23), not core01 and not dmz01:
  - **Not core01:** a core reboot (and its LUKS unlock) would cut the phone's internet, while the
    unlock may need that internet: a loop. Core's default-deny egress (ADR 0010) also stays simple.
  - **Not dmz01:** the DMZ is assumed compromised (ADR 0002), and the user's traffic metadata must not
    pass the least trusted host.
- **Mullvad account:** our own, paid anonymously (Mullvad allows cash or voucher payment); its
  WireGuard key in agenix. Mullvad location in the same region as the Hetzner site (latency).
- **DNS (synergy with S26 own DNS):** tailnet DNS → AdGuard Home (filtering) → Unbound recursive,
  running **in the Mullvad namespace**, so neither Hetzner nor the authoritative servers see the
  user's queries coming from an IP tied to the user (stack plan §4 accepted that cost for recursion;
  this removes it). Fallback upstream: Mullvad's DoH/DoT resolver. The servers' own lookups
  (ACME, bridges) keep using the host resolver, so service egress stays on the Hetzner IP and the
  bridges are not flagged for VPN IPs.
- **Choosing per use** (in the Tailscale app):
  - exit node `egress01` for everyday private browsing;
  - no exit node for banking and streaming, which block VPN IPs (iOS Tailscale has no per-app split);
  - Tor: Tor Browser on the Mac or in the workstation VM for real anonymity; on the iPhone Orbot
    only when needed, which switches Tailscale off for that time (accepted).
- **Fallback exit:** testnixos at home as a second exit node (home line), so an egress01 outage is
  one tap away from working internet.
- **Start now, before W10:** Tailscale's Mullvad exit node add-on (about $5/month, 5 devices) gives
  the same one-VPN result immediately without any server. Trade-off: the Mullvad access is bought and
  provisioned through Tailscale, so Tailscale knows of it and it is tied to the tailnet account. It is
  replaced by egress01 in W10, or kept if the user prefers less machinery.

## Options considered

| Option | For | Against |
|---|---|---|
| Switch VPN apps by hand | no setup | tailnet gone while Mullvad is on (no alerts, sync, apps) |
| Tailscale Mullvad add-on | works today, Mullvad's shared IPs, no server | Tailscale knows and bills it; no own DNS chain |
| Own exit node, plain Hetzner IP | simple | IP tied to the user, datacenter blocks; privacy only against carrier/Wi-Fi |
| **Own exit node into Mullvad** (proposed) | one VPN on the phone, shared exit IPs, anonymous Mullvad account, own DNS chain, kill switch by construction; good lab material (netns, policy routing, WireGuard) | +1 hop of latency, one more host (~€5.50) plus Mullvad (€5), the exit becomes a dependency of the phone's internet |
| Mullvad app with Tailscale inside it | – | not possible on iOS (one VPN) |

## Consequences

- **Bandwidth:** Hetzner Cloud includes 20 TB traffic per month in the EU, ample. The iPhone's Tailscale
  extension and the extra hop set the real limit (expect a few hundred Mbit/s at best, +10–30 ms).
- **Direct connections:** behind mobile CGNAT and a default-deny cloud firewall, Tailscale falls back
  to DERP relays, which are slow. The Hetzner Cloud Firewall allows Tailscale's WireGuard port
  (UDP 41641) inbound on egress01 and core01: authenticated WireGuard only, no service.
- **Cost:** about +€10.50/month (CX23 + Mullvad).
- **Hetzner terms:** a personal VPN exit is fine; no Tor relay or exit is ever run on Hetzner.
- **Observability:** egress01 reports to Prometheus like every host (tunnel up, handshake age, exit IP
  ≠ Hetzner IP as a blackbox check), but logs no user traffic: no flow logs, no DNS query log in AdGuard
  beyond counters (a privacy decision, recorded here).

## Verification

- VM test:
  - with the Mullvad interface down, the exit namespace has no route and a probe from a tailnet client
    fails (no leak);
  - with it up, the exit IP is the tunnel's.
- Smoke on egress01: tunnel handshake younger than 3 min, `curl` through the exit shows a non-Hetzner IP,
  DNS answers come from the namespace's Unbound.
- Tailnet policy tests (ADR 0003): only admin devices may use `tag:egress` as an exit node.
