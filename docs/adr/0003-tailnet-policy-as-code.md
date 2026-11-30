# 0003. Tailnet policy as code, with tests

- Status: proposed
- Date: 2026-11-21

## Context

The tailnet policy today is the admin console's default (every device reaches every device) and lives
outside the repo. With zones (ADR 0002) it becomes the main network control, so it needs review,
history and tests like any other code.

## Decision

- The policy file (HuJSON) lives in the repo (`tailnet/policy.hujson`) with tags `tag:core`, `tag:dmz`,
  `tag:staging`, `tag:egress`, `tag:monitoring`, `tag:ci` and default deny (`grants` only for listed flows).
- **Tests in the file**: Tailscale's `tests` section asserts allowed and denied pairs
  (e.g. `tag:dmz` → `tag:core:5432` denied). Tailscale rejects a policy whose tests fail.
- **Applied by CI**, not by hand: the pipeline (ADR 0008) validates on every branch and applies on
  `main`, with an OAuth client scoped to `policy_file` only (agenix secret, held by the deploy job).
  Candidates: the Tailscale GitHub/Forgejo action, `gitops-acl`, or the Terraform/OpenTofu provider.
- **Servers are tagged** (tagged nodes also have no key expiry, which retires the 2027-01-16 item);
  SSH via Tailscale stays off (OpenSSH, ADR 0007).
- Device posture (OS version, Tailscale version) as an optional later step for admin devices.

## Options considered

| Option | For | Against |
|---|---|---|
| Admin console by hand | no setup | no history, no tests, drift |
| **Policy file in repo, applied by CI** (chosen) | reviewable, tested, the GitOps pattern used in industry | an API credential to protect |
| OpenTofu for the whole tailnet (policy, DNS, keys) | one tool for more cloud resources later (Hetzner too) | more machinery; worth it once Hetzner resources are managed too (W10) |
| Headscale (self-hosted control plane) | no third-party coordination server | the control plane would run inside the stack it secures (a loop); less mature ACL tooling |

## Consequences

- A broken policy can lock admins out: the file keeps an `autogroup:admin` rule as a fixed first entry,
  and the CI job refuses a policy that removes it (a test in the file).
- The OAuth client is a high-value secret: only the protected `main` deploy job can decrypt it.

## Verification

Tailscale's policy tests on every CI run; a smoke check that `tag:dmz` cannot open core's Postgres
or SSH (negative controls, as in `vm-caddy-tailnet`).
