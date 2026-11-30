# 0008. Supply chain and CI: Forgejo primary, a pipeline, building from source in levels

- Status: proposed (open: CI engine, builder, how far to build from source)
- Date: 2026-11-21

## Context

Today the merge gate is the local pre-push hook (`nix flake check`), protection of `main` exists only
in that hook and the permission rules (GitHub's branch protection needs a paid plan), and every binary
comes from cache.nixos.org or a pinned container image. The user wants, long term, everything built
from source in a proper CI pipeline: DevSecOps and automated security in pipelines are their
professional focus, so the pipeline is a learning target in itself.

## Decision

### Repository and gate

- **Forgejo becomes the primary remote** for nixos-config; GitHub becomes Forgejo's push mirror (the
  off-box copy a new machine installs from). Needs a GitHub token for `nixos-config` ([user]).
- **Server-side branch protection** on `main`: no direct pushes except the coordinator's merges,
  required status checks, signed commits required, no force push.
- **Runner** in a microVM (stack plan D2), ephemeral per job, no secrets for branch jobs. Deploy keys
  and the tailnet policy credential exist only in the protected `main` deploy job.
- **Phasing**: in W8 the runner on testnixos runs stages 1–2 only (seconds, little RAM); L3 and closure
  builds stay in the pre-push hook until a builder exists (W11), because builds on testnixos starve the
  services and an evaluation already caused a global OOM (2026-11-18). "Signed commits required" is
  switched on after the YubiKeys are enrolled (W9).

### Pipeline stages (each stage is a required check)

| Stage | Checks | Exists today as |
|---|---|---|
| 1. hygiene | secrets scan (gitleaks), fmt, lint (statix, deadnix, shellcheck) | pre-commit hook |
| 2. policy | eval tests (`eval-*`) as policy-as-code; `systemd-analyze security` thresholds; tailnet policy tests | eval suites |
| 3. build | every host and home closure; closure diff (`nvd`) posted to the PR | `just build`, `just diff` |
| 4. test | VM tests (L3) | `just check` |
| 5. scan | SBOM per closure (sbomnix / bombon), CVE scan of the closure (vulnix) and images (Trivy/Grype), results as PR comment; gate on new criticals | – |
| 6. sign | push outputs to our binary cache, signed with the CI key; provenance attestation (SLSA-style, in-toto) for each host closure | – |
| 7. deploy | staging (testnixos) → smoke → manual approval → prod; a `deploy/<host>/<date>-gen<N>` tag | `just test/smoke/switch` |

**Build once, promote**: hosts substitute their closure from our cache and deploy exactly what CI
built and tested; the deploying side checks the store path and its signature, never rebuilds.

### Building from source: levels

| Level | Meaning | Cost |
|---|---|---|
| 0 (today) | substitute from cache.nixos.org (trust Hydra's key); container images by digest | none |
| 1 | our CI builds every closure; hosts trust only our cache key + cache.nixos.org | builder time for our derivations only |
| 2 | **verify upstream**: `nix build --rebuild` of our own derivations and a sample of upstream ones (reproducibility), diffoscope on mismatches | CPU, learning |
| 3 | **containers from source**: replace pulled images (Immich, TaskTrove, Hermes) by images built with `dockerTools` from Nix-built packages, or by native packages | real packaging work per app |
| 4 | **no binary substitutes at all**: `substituters` = our cache only, everything built from source; nixpkgs' stdenv still starts from a binary bootstrap-tools seed (a full-source bootstrap, as in Guix or nixpkgs' `minimal-bootstrap`, is the far end) | days of CPU per mass rebuild; needs a strong builder |

Recommendation: levels 1–2 with the W8/W11 pipeline, level 3 app by app (TaskTrove first, it is
small), level 4 as a measured experiment on a rented builder.

### Builder

Not on testnixos or core01 (2 cores; builds starve services and hit the OOM seen on 2026-11-18).
Options: an hourly Hetzner server created per pipeline and destroyed after (ephemeral build
infrastructure), or a dedicated box. The cache: attic or harmonia on core01, or the Storage Box.

### Other supply-chain controls

- Renovate on Forgejo for image digests and flake inputs (PRs, not direct commits).
- Signed commits (YubiKey SSH key, ADR 0007), verified by branch protection and the hook.
- Pinned CI actions by commit; the runner image itself built from this flake.

## Options considered (CI engine)

| Option | For | Against |
|---|---|---|
| **Forgejo Actions** (first) | built in, GitHub Actions syntax (transfers to jobs), `actions.ENABLED` already on | Nix needs care in runners (store per job or a shared daemon) |
| buildbot-nix | Nix-native, builds each attribute as its own step, Forgejo/Gitea support | a second CI system to learn |
| Hydra | the upstream NixOS CI | heavy, older UI, less pipeline-shaped |
| Woodpecker | small, container-native | duplicates Actions |

## Consequences

- The merge gate moves from one laptop to a server: it can be bypassed only by changing Forgejo's
  settings, which become part of the audited state.
- Forgejo is down when its host is: local clones and the GitHub mirror cover it; on core01 after W10.
- More credentials to protect (cache signing key, deploy keys, Tailscale OAuth): each in agenix,
  decryptable only by the job that needs it.

## Verification

A PR that adds a known-vulnerable package fails stage 5; an unsigned commit is rejected; a deploy
of a store path not signed by the CI key is refused by the host.
