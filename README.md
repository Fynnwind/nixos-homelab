# nixos-homelab

Reusable NixOS modules for a self-hosted private cloud that is reachable only over a tailnet, with
the tests that hold them to their promises. Everything is declarative and reproducible; hosts,
secrets and live state live in a separate private flake that imports this one.

## What is in it

| Module | What it provides |
|---|---|
| `base`, `networking`, `users` | Nix settings and agenix; default-deny firewall, Tailscale as the only remote entry, DNS-over-TLS, key-only SSH |
| `ingress` | one tailnet-only Caddy for every web service, wildcard TLS via ACME DNS-01, optional OIDC gate (oauth2-proxy) |
| `egress` | per-service HTTPS allowlisting proxies for services that otherwise have no internet access |
| `identity` | Pocket ID (OIDC, passkeys only) with declarative OIDC clients |
| `postgres`, `backup`, `alerts` | one shared Postgres; Borg backups with database dumps and restore tests; failed units post to Matrix |
| `matrix`, `hermes` | non-federating Synapse with WhatsApp/Signal/Telegram bridges; an AI agent in Matrix |
| `nextcloud`, `forgejo`, `notes`, `immich`, `tasktrove` | files and calendars, Git hosting, Obsidian sync, photos, tasks, all behind the SSO |
| `containers` | podman as the single OCI runtime |

Security posture, in layers: no port open to the internet; listeners on loopback behind one ingress
that listens on the tailnet interface only; per-unit kernel-enforced egress filters (systemd
`IPAddressDeny`/`RestrictNetworkInterfaces`, BPF) with audited allowlisting proxies as the only
exceptions. See [docs/architecture.md](docs/architecture.md) and the [ADRs](docs/adr/README.md).

## Tests

`nix flake check` runs the whole pyramid, cached per derivation:

- **L1 static:** nixfmt/shfmt, statix, deadnix, shellcheck, gitleaks.
- **L2 eval suites** (`tests/eval/`): what a module generates (listeners, filters, firewall, vhosts),
  checked without building anything; host flakes re-run them against their hosts.
- **L3 NixOS VM tests** (`tests/`): real systemd, Postgres, Caddy and the services in VMs, e.g.
  that Caddy's interface filter survives tailscaled restarts or that a backup restores.

`just` lists the entry points (`just check`, `just unit <name>`, `just vm <name>`).

## How hosts use it

A host flake takes this repository as input `homelab`, lets its inputs follow the pins here, passes
`inputs` to its hosts and sets `homelab.secrets.dir` to its own agenix directory:

```nix
{
  inputs = {
    homelab.url = "github:<owner>/nixos-homelab";
    nixpkgs.follows = "homelab/nixpkgs";
    agenix.follows = "homelab/agenix";
    home-manager.follows = "homelab/home-manager";
    hermes-agent.follows = "homelab/hermes-agent";
  };

  outputs = { self, nixpkgs, homelab, ... }@inputs: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      specialArgs = { inherit inputs; };
      modules = [
        homelab.nixosModules.base
        homelab.nixosModules.networking
        # ...
        {
          homelab.secrets.dir = ./secrets; # <name>.age files, as each module names them
          homelab.networking = { enable = true; tailnetDomain = "<tailnet>.ts.net"; };
        }
      ];
    };
    # The same test pyramid over the host flake's own tree, hosts and homes:
    checks.x86_64-linux = homelab.lib.checks {
      src = self;
      inherit (self) nixosConfigurations;
    };
  };
}
```

## Public by design

This repository and its history are public, so nothing host- or person-specific may enter it. The
git hooks enforce that (`git config core.hooksPath .githooks`; `nix develop` sets it):

- refuse host-only paths (`secrets/`, `hosts/`, `homes/`, `*.age`);
- refuse every string on a local **denylist**: one fixed string per line (domains, tailnet name,
  names, key fragments), case-insensitive, kept outside every repository at
  `~/.config/nixos-homelab/denylist` (or `git config homelab.denylist <path>`). Without it the hooks
  refuse to run, so set it up on every machine that commits here;
- refuse commit identities that are not a GitHub no-reply address;
- run gitleaks on staged changes and on every pushed commit.

Hooks run on the client and can be skipped, so GitHub enforces the same on the server:

- **CI** (`.github/workflows/check.yml`) runs on every push and pull request: the leak guard with the
  denylist from an encrypted Actions secret (its public log shows counts and file names, never a
  match), gitleaks over the full history, then `nix flake check` including the VM tests.
- **A ruleset on `main`** requires both CI jobs, forbids force pushes and deletion. `main` therefore
  moves only to commits CI has already passed: push a branch, wait for green, then
  `git push origin <branch>:main` (a fast-forward) or merge a pull request.
- **Secret scanning with push protection** rejects known token formats before they land.

A pushed branch is public at once: CI detects a leak, it cannot prevent one. That is why the local
pre-push hook stays the first line.
