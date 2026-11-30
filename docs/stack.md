# Stack plan: minimal working private cloud

Service catalog and build order for everything the user wants to host. Source: the user's
`Future_IT_setup.md` (2026-11-16), triaged here. testnixos builds, tests and **measures** each piece;
target hardware is chosen from the measurements later (S07). Sessions that build these pieces are on
the [session board](sessions/INDEX.md).

## 1. What the MVP is for

The test for "minimal working": **the user can stop using the commercial cloud for daily work**, i.e.
the things touched every day from iPhone and Mac. Ranked by how often the user touches them:

| Daily use | Today (commercial) | MVP answer |
|---|---|---|
| Chat, bridges, agent | WhatsApp/Signal/Telegram apps | Synapse + bridges + Hermes ✓ (running) |
| Notes | Obsidian + its paid sync | **Obsidian LiveSync** (CouchDB) |
| Documents, spreadsheets | Word/Excel/Pages | **Local apps on synced files** (LibreOffice/Word/Pages via the Nextcloud client and the iOS Files app); OnlyOffice dropped 2026-11-18 |
| Files, calendar, contacts | iCloud Drive / Calendar / Contacts | **Nextcloud** (WebDAV, CalDAV, CardDAV); tasks in TaskTrove (§7) |
| Code, this repo | GitHub | **Forgejo** for own repos; this repo's primary remote stays off-box (§6) |

Everything above sits on a **platform** layer that is not visible to the user but decides whether the
stack survives the move to real hardware: naming/TLS, one identity provider, one database server,
backups, alerting and measurement. Platform comes first because two of those pieces are expensive to
retrofit:

- **Identity before accounts.** Turning SSO on after Nextcloud/Forgejo accounts exist means linking or
  migrating every account. With Pocket ID first, every app is born with OIDC.
- **Backups before data.** The first file in Nextcloud is the first thing that cannot be rebuilt from
  this repo.
- **Stable names before clients.** iPhone CalDAV/CardDAV accounts, Obsidian, git remotes and the
  OnlyOffice app all store URLs. If those URLs contain `testnixos.…ts.net`, every client must be
  reconfigured on the hardware move. A name that does not contain the host makes the move invisible (§3 D1).

## 2. Reasoning per MVP service

- **Nextcloud** (nixpkgs module, rule 1: `nextcloud35` exists, one of the best-maintained NixOS
  modules). It is the hub that makes other list items free:
  - **CalDAV tasks:** sync with iOS Reminders, so GTD starts there before Vikunja is needed.
  - **WebDAV:** Zotero attachment storage needs no Zotero server.
  - **Auto-upload:** the iOS app's photo upload bridges the gap until Immich arrives.
  - **Scope stays narrow:** files, calendar, contacts, tasks and the OnlyOffice connector. Every
    extra Nextcloud app is more PHP to upgrade.
- **OnlyOffice: dropped (user, 2026-11-18), see [S15](sessions/S15-onlyoffice.md) on `wip/onlyoffice`.** For one user,
  Nextcloud sync plus local office apps covers it; the community edition is view-only on phones, idles at
  ~430 MiB (+3 GiB disk) and adds a file converter as attack surface. Back on the table for collaboration or
  browser-only editing. Original reasoning: (nixpkgs `services.onlyoffice` 9.3.1; compare with upstream in its session, fall
  back to a pinned container per policy rule 3).
  - **Why not Collabora:** OnlyOffice has better .docx/.xlsx fidelity; Collabora is also in nixpkgs
    but is ODF-first.
  - **Pages:** .pages files cannot be opened anywhere outside Apple's apps. Export them once to .docx.
  - **Verify in the session:** whether the community edition allows mobile editing, and its
    connection limit. OnlyOffice is also the heaviest MVP piece (§5).
- **Obsidian LiveSync** (nixpkgs `services.couchdb` 3.5.1).
  - **Why LiveSync:** real-time sync to iOS, end-to-end encrypted by the plugin (passphrase), tiny
    server. Syncthing has no good iOS client; WebDAV via Nextcloud syncs files without merging
    conflicts.
  - **Reaching it:** over the tailnet. The iPhone stays on Tailscale anyway (the user's own
    requirement).
  - **Agents (decided 2026-11-16):** they read and write `Inbox/Agents/` only. livesync-bridge
    writes just that subfolder to a server folder, which is git-versioned and mounted into Hermes.
    Design, the 2026-11 sync-tool sweep and the fallbacks are in [S14](sessions/S14-notes.md).
- **Forgejo** (`forgejo-lts` 15, rule 1; decision record in [S13](sessions/S13-forgejo.md)). Repos, OIDC through Pocket ID, push mirrors to GitHub as the
  offsite copy.
  - **CI runner later:** a runner executes arbitrary code with Nix and the network. It gets its own
    session and its own isolation (§4).
- **Pocket ID** (nixpkgs 2.19.1, rule 1). Passkey-only OIDC: one login on iPhone and Mac, about 50 MB
  of RAM.
  - **Clients without OIDC:** DAV clients and CouchDB do not speak OIDC. They use Nextcloud app
    passwords and CouchDB users, which is normal and documented per service.

## 3. Platform decisions

**D1 Naming and TLS: decided 2026-11-16, own domain** (design in [S09](sessions/S09-platform.md); the
Matrix ID question that follows from it is D1b there). Tailscale issues a certificate for one name per node, so N services
need either paths, ports or names. Several apps (Immich, Pocket ID, OnlyOffice callbacks) break under
sub-paths.

| Option | URLs | Survives a hardware move | Cost |
|---|---|---|---|
| **Own domain, wildcard cert via DNS-01** (recommended) | `cloud.example.org`, `git.example.org` → tailnet IP (split DNS / A record to 100.x) | yes: clients never see the host | domain + DNS provider API token (agenix); Caddy needs egress to ACME + the DNS API (a second audited exception, like push) |
| Ports on the MagicDNS name | `testnixos.…ts.net:8443` | no: every client re-pointed | none |
| Tailscale Services (one virtual name per service) | `cloud.<tailnet>.ts.net` | partly: still the tailnet's name, tied to Tailscale | node must be tagged (also ends key expiry); newer feature, verify on this tailnet |

**D2 Isolation model.**
- **Core stack:** plain NixOS services on the host, each unit hardened with systemd. Matrix already
  works this way (`isolation.nix`).
- **microVMs only at real trust boundaries:** the finance stack (§4) and later agents and CI runners.
- **Why not one microVM per service** (as in oddlama's config): every guest pins its own kernel and
  RAM, and on 7.6 GB that is the difference between fitting the MVP and not. microvm.nix gets tried
  first on the finance stack, where the boundary pays for itself.

**D3 Shared platform modules.** Extracted once, then used by every service the same way:
- **`homelab.ingress`:** Caddy, tailnet-only, a vhost per service, certificates per D1. Taken out of
  the matrix module; the isolation layers stay.
- **`homelab.postgres`:** one server, a database per service, dumps registered with the backup.
- **`homelab.backup`:** borg jobs fed by each module's own list of paths and databases; local repo
  in the lab, offsite repo [user] before real data matters.
- **`homelab.alerts`:** failed units, failed backups and smoke regressions post to a Matrix room.
  This uses the stack we already run instead of adding ntfy, whose instant iOS push would need
  another egress exception through ntfy.sh. ntfy stays in the catalog if Matrix proves too heavy for
  machine alerts.

**D4 Per-service definition of done** (every service, same shape, so similar things look alike):
1. Module `modules/nixos/<service>.nix` with `homelab.<service>.enable` and a header that gives the
   packaging-policy reason.
2. Vhost via `homelab.ingress`, a database via `homelab.postgres`, an OIDC client via Pocket ID where
   the app supports it.
3. Backup registration (paths and databases) and a restore path.
4. VM test `tests/<service>.nix` and a `smoke` section.
5. A capacity row in §5: RAM idle and peak, CPU, state size and growth, build cost. `just capacity`
   reads them from systemd accounting.
6. Client setup notes for iPhone and Mac.

"Offloaded" (the user's term) means a service that stays in this repo complete with test and
measurements but has `enable = false` on testnixos. `just check` keeps it building, so it does not
rot while the lab runs something else.

## 4. Beyond the MVP

**Stage 2:** same platform, one session each, in order of daily value.
- **DNS: AdGuard Home + Unbound** (first after the MVP core; user, 2026-11-16).
  - **Unbound resolves recursively itself** (iterative from the root) instead of forwarding to a
    public resolver: no single third party sees every query. QNAME minimisation, local DNSSEC
    validation, prefetch and serve-expired.
  - **Cost:** queries leave unencrypted, so the uplink provider (ISP or VPS host) sees them, much as
    it already sees TLS SNI. Unbound also gets the third audited egress exception: port 53 to
    anywhere, for its unit only.
  - **AdGuard Home** filters in front of it, on loopback.
  - **Split DNS** answers `*.<zone>` inside the tailnet and replaces S09's public A record.
  - **Rollout:**
    1. Split DNS goes live first. It only carries the zone's names, whose services are on the lab
       anyway.
    2. Ad-blocking as the tailnet's global resolver makes every lookup depend on the box, so it
       comes on target hardware.
- **Immich:** photos. High value, but the heaviest service (ML) and the biggest storage driver.
  **S15a done 2026-11-18** (test subset): ~3 s and ~10 CPU-s per file, +1.2 GiB RAM, originals ~1.1 MiB per photo,
  transcodes ~67 % of a video. Sizing input for the target hardware.
  Pulled into W7 as [S15a](sessions/S15a-immich.md) ([user] 2026-11-18) with a **test subset**: the library
  (~12,300 items, likely 60–150 GB) moves only on the target hardware, after the off-site backup.
- **Stirling-PDF, FreshRSS** (+ kill-the-newsletter): small, nixpkgs modules exist.
- **Tasks:** TaskTrove as [S15b](sessions/S15b-tasktrove.md) ([user] 2026-11-18, Vikunja dropped): a pinned
  container behind a Pocket ID gate; license and maintenance risks are in its decision record.
- **Forgejo runner:** in a microVM (D2).
- **Time Machine target:** Samba with `fruit` for Mac backups (iPhone → Mac → TM). Storage-heavy,
  so it drives hardware sizing.

**Finance stack:** a separate trust boundary; its own planning session.
- **Bitcoin and Lightning:** `nix-bitcoin` (policy rule 2, upstream-maintained, hardened per
  service). It covers bitcoind, LND, electrs/Fulcrum (for BitBox), mempool and RTL. nixpkgs has
  bitcoind and lnd packages but no LND, electrs or mempool modules. Check LNDhub and Circuit Breaker
  against nix-bitcoin then; Redis comes with mempool.
- **Finance apps:** Firefly III or Actual (both in nixpkgs) [user].
- **Built in a microVM on testnixos and tested on regtest/signet.** Mainnet does not fit the lab
  (122 GB free against roughly 1 TB with indexes): its requirements come from known figures plus
  the signet measurements, and are a target-hardware line item.

**Later catalog:** OnlyOffice (S15 work on `wip/onlyoffice`), Node-RED, rmfakecloud (nixpkgs 0.0.31), Excalidraw, HedgeDoc, Penpot,
LibreTranslate, Syncthing, Homebridge, media (Jellyfin/Plex + *arr, all in nixpkgs).
- **AI (Ollama, Open WebUI, anythingllm, Milvus):** testnixos has no GPU, so it only measures small
  CPU models; real AI sizing is a hardware question.

**Not hosted here, with reasons:**
- **Mac apps:** client side.
- **Security tooling** (MISP, Velociraptor, Zeek, Snort, fuzzers): a separate security lab, not
  private cloud. Tooling that protects this stack (monitoring, detection, CI scans) is in [architecture.md](architecture.md).
- **Portainer:** redundant with Nix.
- **Mailcow:** mail stays with a provider ([ADR 0011](adr/0011-mail-with-a-provider.md)).
- **Passulo, Mailchain, Filedonkey, Jolla:** not services.
- **Oracle free ARM:** a target-hardware candidate (S07), not a service.

## 5. Resource budget (testnixos: 2 cores / 4 threads, 7.6 GB RAM, 122 GB free disk)

Measured 2026-11-16 23:57 with `just capacity` (20 h uptime; current / peak memory per unit, the
Hermes container counted separately because podman runs it outside `hermes-agent.service`). The other
numbers are **estimates to be replaced by measurements** in each session.

| Unit (measured) | CPU avg | Mem now / peak | Disk |
|---|---|---|---|
| matrix-synapse | 1.3 % | 205 / 380 MiB | 3.7 GiB (media) |
| hermes-agent + container | 0.9 % | 59 + 502 / 78 + 721 MiB | 219 MiB |
| postgresql | 0.2 % | 230 / 265 MiB | 238 MiB |
| mautrix-whatsapp / signal / telegram | 0.0 % | 64 / 90 / 46 MiB | 20 / 6 / 5 MiB |
| caddy, tailscaled, tinyproxy | ≤ 0.3 % | 45 / 50 / 2 MiB | – |
| pocket-id (S11) | ~0 % | 14 MiB | Postgres DB + `/var/lib/pocket-id` (KiB) |
| nextcloud: php-fpm (`max_children` 8), nginx, redis (S12) | ~0 % idle | 58 MiB (php peak 51) | state 316 KiB + data; closure +1.1 GiB; maintenance 1.5 s per backup |
| forgejo + egress-forgejo (S13) | 1.1 % first 3 min | 106 / 121 MiB + 2 / 3 MiB | state 72 KiB + repos; closure +161 MiB |
| couchdb + notes-bridge (S14) | ~2 % (after the busy-wait fix) | 47 MiB + bridge (Deno, measure in S16) | closure +359 MiB; vault DB ciphertext |
| borgbackup-job-local (nightly, S10) | 55 s run, 43.5 s CPU | – / 735 MiB | repository 3.3 GiB (grows with the media store) |
| **Host** | load ~0.1 idle | 2.1 of 7.7 GiB in use | / 52 of 182 GiB; closure 5.7 GiB |

| Piece | RAM peak | Note |
|---|---|---|
| Running stack (Synapse, Postgres, Caddy, 3 bridges, Hermes + container, tailscaled) | 1.3 GiB now, 1.7 GiB sum of peaks (measured) | the earlier 0.85 GB missed the Hermes container |
| Pocket ID | 14 MiB (measured, S11) | Go binary |
| Nextcloud (php-fpm + Redis) | 0.3–0.6 GB | grows with concurrent clients |
| ~~OnlyOffice (+ RabbitMQ)~~ | measured ~430 MiB idle (S15) | dropped 2026-11-18 |
| CouchDB | 0.1–0.2 GB | |
| Forgejo | 0.2–0.3 GB | |
| **MVP total** | **~3.5–5.5 GB** | fits; at the upper end, builds (max-jobs 2) lean on zram |
| Immich (server + ML + Redis) | +1.2 GiB at import peak, ~1.1 GiB idle (measured, S15a) | ML on demand; full library needs the target hardware |
| TaskTrove + OIDC gate | 87 + 30 MiB (measured, S15b) | Node app, oauth2-proxy |

## 6. Repository and GitHub

- **One private repo** on GitHub (`nixos-config`).
  - **Why one:** all stacks share conventions, the lock file and the test harness; separate repos
    drift apart.
  - **Why private:** the history holds the tailnet name, usernames and encrypted secrets.
  - **Separating finance:** a separate directory and composition plus its own agenix recipients,
    not a separate repo.
- **The lab pushes with a repo deploy key** (`~/.ssh/github`, `modules/home/ssh.nix`, GitHub's host
  key pinned). A leaked key from this box, which runs bridges and an agent with internet access,
  reaches one repo and not the whole account.
- **The primary remote stays off-box.** Forgejo hosts the other repos and mirrors them to GitHub,
  but this repo cannot back itself up on the machine it configures.
- **Planning stays in `docs/`** (this file, the session index, the briefs). Claude reads and edits it,
  it is versioned with the code, and it moves with the repo. GitHub Issues/Projects would need a
  GitHub token on the lab and are not worth it yet.
- **Branches:** pull, rebase, merge and push rules are in CLAUDE.md "Git workflow", enforced by
  `.githooks/pre-push`. In short: `main` is pushed after every merge. Session branches are pushed while running
  (off-box copy of work in progress) and deleted after merge.
- **Later:** a `deploy/<host>/<date>` tag at each `just switch`, so generations map to commits on
  GitHub too.

## 7. R1 decisions (user, 2026-11-18 – 2026-11-21)

Recap after W7. The target architecture that follows from it is [architecture.md](architecture.md),
its decisions are in [`adr/`](adr/README.md).

- **Mail:** a privacy-focused provider on `example.org` (mailbox.org recommended), aliases via
  SimpleLogin/addy.io; no self-hosted mail ([ADR 0011](adr/0011-mail-with-a-provider.md)).
- **Tasks:** TaskTrove stays the GTD tool. iOS Reminders over CalDAV lacks tags, subtasks, sections and
  flags, so it is no GTD option. Vikunja is reconsidered once it has native Mac/iOS apps (TaskTrove's
  iOS web app is weak). Calendar stays Nextcloud CalDAV in Apple Calendar; a TaskTrove → calendar feed
  of dated tasks is decided after a few weeks of use.
- **Device backups:** none beyond git and borg. Not needed: Apple Health, Wallet, call history, voice
  memos, a Mac backup. The iPhone keeps iCloud's free tier with Advanced Data Protection for settings.
- **SMS/iMessage:** no iPhone bridge exists (iOS exposes no SMS access; mautrix-gmessages needs
  Android, mautrix-imessage an always-on Mac). History stays in iCloud Messages; open.
- **Mac dotfiles:** brew plus plain config files (zshrc, git, ssh) in their own repository on Forgejo;
  no Nix on the Mac.
- **Identity and recovery:** two YubiKeys, TOTP seeds on the keys, 2FAS Auth as the authenticator app,
  Vaultwarden as the password manager (proposed, [ADR 0012](adr/0012-vaultwarden.md)), no recovery loops
  ([ADR 0007](adr/0007-hardware-backed-identity.md)); prerequisite for the iPhone's
  erase-after-10-attempts, which the user wants to turn on.
- **Long-term goal:** from a foreign PC, pull everything needed from the homeservers and work in a
  fully integrated, secure workstation VM (a `nixosConfigurations.workstation`, YubiKey as trust anchor).
- **Privacy egress (2026-11-21):** Mullvad (VPN, DNS) and occasionally Orbot next to Tailscale on the iPhone,
  which allows one VPN at a time: Mullvad behind an own exit node, proposed in [ADR 0013](adr/0013-private-egress.md).
- **Next:** reliability and infrastructure before new services, on Hetzner (core + DMZ + Storage Box),
  with the backbone (zones, observability, security tooling, alert space in Matrix) designed first.
- **DevSecOps:** a full CI pipeline with automated security checks, working towards building
  everything from source ([ADR 0008](adr/0008-supply-chain-and-ci.md)); the user's professional focus.
