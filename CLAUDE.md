# nixos-homelab: homelab NixOS modules

The public half of an infrastructure-as-code homelab: reusable NixOS modules for a private cloud stack
behind a tailnet, their tooling and their tests. Hosts, secrets, live state, plans and session briefs
live in a **private host flake** that takes this one as input `homelab` (README "How hosts use it").
Consistency matters more than cleverness: similar things must look alike.

## Public by design

Everything here is public, including history, so nothing host- or person-specific ever enters it:
no domains, tailnet names, IPs, user names, Matrix IDs, keys or `.age` files. Modules take such data
as options; the host flake sets them.

- **Leak guard** (`.githooks/leak-guard.sh`), run by pre-commit and pre-push: refuses host-only
  paths (`secrets/`, `hosts/`, `homes/`, `*.age`), any string from the local denylist (fixed strings,
  case-insensitive; `git config homelab.denylist`, default `~/.config/nixos-homelab/denylist`, kept
  outside every repository), commit identities that are not a GitHub no-reply address, and whatever
  gitleaks finds. No denylist = refused (fail closed). The pre-push side checks every pushed commit:
  content, file names, messages and identities.
- A leak that reached the remote cannot be taken back: rotate what leaked, then rewrite (user only).

## Layout

```
flake.nix                  inputs (the pins host flakes follow), nixosModules, homeModules, tooling, checks, lib.checks
modules/nixos/<concern>.nix | <concern>/default.nix   reusable, exported as nixosModules.<concern>
modules/home/<concern>.nix  user environment (home-manager), exported as homeModules.<concern>
nix/tooling.nix            treefmt, lint, devShell        nix/checks.nix   flake checks (test pyramid)
tests/<name>.nix           NixOS VM tests -> checks.<system>.vm-<name>
tests/eval/<name>.nix      eval tests (unit layer) -> checks.<system>.eval-<name>
scripts/                   scripts modules and tests embed (restore-test.sh, unit-allowed-ifaces.sh)
.githooks/                 pre-commit (leak guard, gitleaks, fmt, lint) · pre-push (leak guard, gitleaks, main gate)
docs/architecture.md       target architecture (zones, observability, security layers, threat model)
docs/stack.md              service catalog, resource budget, decisions
docs/adr/                  architecture decision records
justfile                   module workflow entry points; `just` lists them
```

## Flake & module conventions

- **One concern per module**, exported in `nixosModules` and imported by hosts via
  `inputs.homelab.nixosModules.<name>` (host flake). Hosts never contain service config, only composition and
  host facts (hardware, NIC names, lid quirks, which modules run).
- **External flake modules are imported by the module that uses them** (`inputs.agenix…` in `base`,
  `inputs.hermes-agent…` in `hermes`), never globally in `flake.nix`.
- New machine = a host in the private host flake. Nothing in this repository may hardcode a host name,
  NIC, domain, IP, user or secret: it is public (Public by design, below).
- **Every module is option-based (S02, S06):** `options.homelab.<concern> = { enable = mkEnableOption …; … }`
  with `config = mkIf cfg.enable { … }`. Hosts keep their data in one `let` block at the top of
  `hosts/<name>/default.nix` and set `homelab.<concern>` from it; specialArgs carry only `inputs`.
  agenix wiring only where the agenix module is loaded (`options ? age`), so modules stay VM-testable.
- Inputs: pin via `flake.lock`; add `inputs.nixpkgs.follows = "nixpkgs"` unless the input is known to
  need its own nixpkgs (hermes-agent currently does; that is why the lock holds two nixpkgs).

### Style inside a .nix file (enforced: nixfmt, statix, deadnix)

- First line: `# <purpose in one sentence>`. Then the argument set listing **only used args**.
- **Group by attribute root**, one `services = { … };`, one `boot = { … };` per file (statix W20).
  Dotted paths only for a single leaf (`console.keyMap = "de";`).
- Order: `imports` → `let` bindings → `age.secrets` → main service → supporting services
  (db, proxy) → `systemd.*` → firewall.
- Ports, URLs and IDs a module repeats live in its `let` block once and are referenced.
- Comments explain *why* (quirk, upstream bug, decision), not what the option name already says.
- `with pkgs;` only inside package lists. Use `config.services.<x>.package` over `pkgs.<x>` when
  referring to a binary of a configured service.

## Packaging policy (nixpkgs vs containers)

Choose top-down, stop at the first that fits; write the reason in the module header comment.

1. **nixpkgs module + package**, if the package tracks upstream (compare `nix eval nixpkgs#<pkg>.version`
   with the upstream release) and the module covers what we need.
2. **Upstream-maintained flake module** (like hermes-agent), if upstream owns and tests it.
3. **OCI container** via `virtualisation.oci-containers` when nixpkgs is outdated, incomplete or needs
   patching: image pinned by tag **and** digest, config from Nix-generated files or agenix env files,
   state under `/var/lib/<service>`, ports bound to `127.0.0.1` and exposed via Caddy.
   One container runtime per host: **podman** (NixOS default); hermes supports
   `container.backend = "podman"`.
4. Never: large `overrideAttrs`/patch stacks to keep an outdated nixpkgs package alive.

## Secrets (agenix)

- No secret and no `.age` file lives here. Modules declare `age.secrets.<name>.file =
  config.homelab.secrets.dir + "/<name>.age"` inside `lib.optionalAttrs (options ? age)`;
  `homelab.secrets.dir` (option in `base`, next to the agenix import) is set by the host flake to its
  `secrets/` directory as a path literal. A new secret = a new fixed file name here + the `.age` file
  and recipient entry in the host flake.
- Modules consume secrets via `config.age.secrets.<name>.path`, never via store paths or inline values.
- VM tests never load agenix: they pass test secrets inline.

## Testing pyramid & when to run it

| Layer | What | Command | Time | Run when |
|---|---|---|---|---|
| L1 static | nixfmt/shfmt, statix, deadnix, shellcheck | `just fmt`, `just lint` | s | after every edit; pre-commit hook enforces |
| L2 eval | eval tests (module on its own) | `just unit <name>` | s | every change; the host flake re-runs them against its hosts and runs `just same` |
| L3 VM | NixOS VM tests in `tests/` (KVM available) | `just vm <name>`, `just check` | min | before deploying a change to a module that has a test; add a test when a module gets non-trivial logic (DB init, appservice registration, proxy routing) |
| L4 live | activate and smoke on a host | host flake: `just test` → `just smoke` → `just switch` | min | every deploy |

`just check` (= `nix flake check`) runs L1 (including a gitleaks scan), the eval suites and every VM test; results are cached per derivation hash,
so unchanged layers do not re-run. VM tests must not depend on agenix: pass test secrets inline. Tests
reference single files as path literals (`${../scripts/x.sh}`), never `${self}/…`: the whole source tree
changes with every commit, docs included, and would make the test re-run each time.

How the layers map to software-project terms:
- **Unit:** L1 plus eval tests (below). These check what a module *generates* without
  building or booting anything.
- **Integration:** L3 VM tests. Real systemd, Postgres and Caddy in one or several VMs.
- **End-to-end:** L4 smoke on the live host, plus the `[user]` client checks (phone, Mac).

**L2 eval tests** (`tests/eval/<name>.nix` → `checks.eval-<name>`, `just unit <name>`; S09). A suite is
`{ module; appliesTo; tests; }`:
- **`module`:** a minimal configuration that imports the module (via `self.nixosModules.<name>`) with
  test options. It shows what the module promises on its own.
- **`appliesTo config`:** selects the hosts the suite also runs against, which proves a host does not
  weaken the module.
- **`tests config`:** a `lib.runTests` set of `{ expr; expected; }`.

The check derivation carries only the verdict, so it stays cached until a result changes. Suites:
`eval-matrix` (the isolation layers), `eval-postgres`, `eval-ingress`, `eval-backup`, `eval-alerts`, `eval-identity`, `eval-nextcloud`, `eval-forgejo`, `eval-notes`, `eval-immich`, `eval-tasktrove`. Add a suite with every new
module that has security-relevant settings (listeners, filters, firewall, vhosts); they take
seconds where a VM test takes minutes.

### Test gates (which stage runs which layers)

| Stage | Gate | Enforced by |
|---|---|---|
| commit | leak guard, gitleaks, fmt, lint (L1) | `.githooks/pre-commit` |
| push branch | leak guard + gitleaks over the pushed commits | `.githooks/pre-push` |
| push `main` (asks) | the same, then `nix flake check` at the pushed commit (L1–L3) | `.githooks/pre-push` |
| server (every push/PR) | leak guard (denylist from the `LEAK_DENYLIST` secret), gitleaks, `nix flake check` with VM tests | `.github/workflows/check.yml` |
| `main` on GitHub | both CI jobs required on the commit; no force push, no deletion | repository ruleset `main` |
| host | the host flake's own check: its hosts and homes build, eval suites against its hosts, `just same` | host flake |

## Commit policy

Conventional Commits: `<type>(<scope>): <imperative summary, ≤ 72 chars>`.

- Types: `feat` new capability/service · `fix` broken behaviour · `refactor` no behaviour change
  (**toplevel identical**, proven with `just same`) · `style` formatting only (also identical) ·
  `perf` · `test` VM tests/smoke · `build` tooling, flake outputs, justfile · `chore` lock bumps,
  ignores, housekeeping · `docs` · `revert`.
- Scope = module or area: `base`, `networking`, `users`, `matrix`, `hermes`, `containers`, `home`,
  `secrets`, `flake`, `tooling`. New modules use their concern
  name (`ingress`, `postgres`, `notes`, …). Omit if repo-wide.
- Body: *why*, plus how it was verified (`toplevel unchanged`, `vm-matrix passes`, `smoke ok`).
  Breaking changes (state migration, renamed secret, port change) get a `BREAKING CHANGE:` footer.
- When: one logical change per commit, once L1+L2 pass. Never mix refactor and behaviour change.
  `flake.lock` updates get their own `chore(flake): update <input>` commit.
- Multi-step work never lands on `main` commit by commit: it goes on a branch (next section).

## Git workflow

- `origin` = public GitHub repository. `main` only moves forward (fast-forward), always passes
  `nix flake check`, and is what host flakes lock to.
- **How `main` moves:** push the branch, wait for CI (`leaks`, `nix flake check`) to pass on it, then
  `git push origin <branch>:main` (fast-forward) or merge a pull request. The ruleset refuses any
  commit CI has not passed, and any force push or deletion. Hooks are feedback; the ruleset is the gate.
- Multi-step work goes on `wip/<topic>` (or a session branch) and lands on `main` with
  `git merge --no-ff`. Pushed `main` is never rewritten; mistakes are corrected with `revert`.
- `flake.lock` updates get their own `chore(flake): update <input>` commit; host flakes follow these
  pins, so every bump is a host change too (the host flake proves it with `just build`/`just diff`).
- **Needs the user's OK:** every push of `main`, any force push, `--no-verify`, repository settings
  on GitHub.
- Identity for this repository: a GitHub no-reply address (`git config user.email`), never a host
  or personal mail address. The hooks refuse anything else.

## How changes reach a host

Work on a module here, then in the host flake: `nix flake update homelab` (or, before pushing,
`--override-input homelab path:../nixos-homelab` for `just eval`/`just test`), and deploy from there.

## Network policy: tailnet-only Matrix

Synapse is a private hub for the bridges, Hermes and the user's clients: no federation, no direct
internet. Enforced in layers by `modules/nixos/matrix/isolation.nix` (Synapse config, loopback
listeners, per-unit systemd egress filters, MagicDNS-only name), `homelab.postgres` (loopback only)
and `homelab.ingress` (Caddy's unit filter, 443 on tailscale0 only), and verified by `eval-matrix`,
the `isolation` sections of `just smoke` and the `isolation:` subtests of `just vm matrix`. The only
egress is push to allowlisted gateways via a local tinyproxy (`pushGateways`). Outside Matrix, the
`acme-*` oneshot that renews the zone certificate reaches Let's Encrypt and deSEC (S09); Caddy itself
keeps no egress, and neither do Pocket ID, Nextcloud (php-fpm, cron, setup), CouchDB and livesync-bridge (S14), Immich server/ML/Redis and TaskTrove + its
gate (S15a/b, unit filters on the container cgroups; TaskTrove in a netns with only `lo`), `alert@` and the backup jobs (loopback
only). On the host every zone site name resolves to 127.0.0.1 (`homelab.ingress`, S12), so server-side
callers (Nextcloud fetching Pocket ID's discovery) stay on loopback through Caddy. Anything that weakens
a layer needs the user's OK and a smoke + VM-test update.
Bridges and Hermes are exempt by necessity: they must reach Signal/WhatsApp/Telegram/the LLM API.
Forgejo's push mirrors are the third audited exception (S13): `forgejo.service` is loopback-only and reaches
`github.com` only through its own allowlisting proxy `egress-forgejo` (`homelab.egress`); smoke checks both sides.
