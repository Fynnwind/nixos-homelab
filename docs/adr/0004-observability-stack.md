# 0004. Observability stack: Prometheus, Loki, Grafana

- Status: proposed (open: engine and placement)
- Date: 2026-11-21

## Context

Today: failed units post to `#alerts`, `just smoke` and `just capacity` run by hand. Unwatched:
regressions that fail no unit (Caddy losing tailscale0), a dead Synapse (alerts travel through it),
trends (disk, memory, certificate expiry). The user wants Grafana for detail, from the browser and the
iPhone, and a stack worth learning professionally.

## Decision

- **Metrics**: Prometheus (nixpkgs module) + node, systemd, Postgres, blackbox exporters and Caddy's
  built-in metrics; borg and smoke results as textfile metrics.
- **Logs**: Loki, fed by Grafana Alloy reading journald; retention 30 days on core, longer for the
  security stream (ADR 0009).
- **Dashboards**: Grafana behind `homelab.ingress`, login through Pocket ID (generic OAuth, groups →
  roles); dashboards and data sources provisioned from the repo.
- **Alerting**: Prometheus alert rules → Alertmanager (routing in ADR 0005); rules unit-tested with
  `promtool test rules` as an L2 check.
- **Placement**: collection on core01 (where most targets are); testnixos runs its own Prometheus that
  probes core01 and dmz01 from the outside, and is scraped back, so each side notices the other's death.
- **Egress**: none for Grafana, Prometheus, Loki (update checks, phone-home and plugin downloads off),
  same unit filters as every other service; an `eval-observability` suite proves it.

## Options considered

| Option | RAM (rough) | For | Against |
|---|---|---|---|
| **Prometheus + Loki + Grafana** (recommended) | 0.5–1 GB | the industry standard; PromQL/LogQL skills transfer; best nixpkgs modules | three components; Loki tuning |
| VictoriaMetrics + VictoriaLogs + Grafana | 0.2–0.5 GB | lighter, PromQL-compatible, simple | less common in job postings; smaller ecosystem |
| Netdata | 0.2 GB | instant dashboards | phone-home defaults, cloud-first, less to learn |
| Zabbix | 1 GB+ | classic enterprise monitoring | agent-centric, older model, heavier |

## Consequences

- testnixos (7.7 GB) gets the stack in W8 for the lab phase: measure first (S16 must still fit).
- Grafana on iPhone is a web app (no general dashboard app); the Grafana IRM app is about on-call, not
  dashboards.

## Verification

`eval-observability` (listeners on loopback/tailnet, no egress), a VM test that an alert rule fires and
reaches a fake Matrix receiver, smoke: every target `up`, the dead-man's switch pinged within 24 h.
