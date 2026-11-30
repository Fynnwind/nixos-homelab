# 0012. Vaultwarden as the password manager, with loop rules

- Status: proposed
- Date: 2026-11-21

## Context

The user wants to move passwords off iCloud Keychain to a self-hosted Vaultwarden (Bitwarden-compatible
server). A password vault on the stack is the textbook recovery loop: the vault holds the credentials
needed to repair the stack that hosts the vault. The question is not whether to host it but which
dependencies must never point back into it (ADR 0007, no-loop rule).

## Decision

### Hosting (policy rule 1)

- nixpkgs module and package (`services.vaultwarden`, 1.37.5 and web vault 2026.10.1 in our pinned
  nixpkgs; compare with upstream in the brief), `dbBackend = "postgresql"` on the shared Postgres.
- Tailnet-only vhost `vault.<zone>` via `homelab.ingress`, no egress (no push relay, no icon fetching
  from the internet, no SMTP; see Consequences), unit filters like every service, `eval-vaultwarden`.
- **Signups off**; the user account is created once, by invitation from the admin panel, then the
  admin panel is **disabled** (no `ADMIN_TOKEN`); re-enabled only for maintenance with an argon2-hashed
  token from agenix.
- **Native clients are the trust path**: the iOS app, the Mac app and the browser extension come from
  their stores, not from our server. The web vault (served by the server) is used only for setup tasks
  that need it, since a compromised server could serve modified JavaScript to it.

### Loop rules (what must never depend on the vault)

| Must work without the vault | Lives instead |
|---|---|
| Vaultwarden master password | memorised, plus a sealed paper copy |
| Vaultwarden's second factor | FIDO2/WebAuthn on both YubiKeys (not TOTP, never a TOTP stored in the vault) |
| borg passphrases and repository keys | paper sheet (a copy in the vault is fine) |
| agenix decryption | YubiKey recipients (ADR 0007) and host keys |
| Tailscale, Hetzner, Apple ID, mail, GitHub, deSEC logins | YubiKey FIDO2; their passwords in the vault are a copy, the paper sheet holds the recovery codes |
| 2FAS backup file | offline, outside the vault |
| Pocket ID | passkeys on the YubiKeys; **Vaultwarden does not log in through Pocket ID** (no SSO, no OIDC gate in front) |

### Availability

- **Every client keeps an encrypted offline copy** of the vault: when core or the tailnet is down,
  passwords can still be read and autofilled; only changes wait for the server. So an outage blocks
  edits, not access.
- **Cold-start drill** (runbook, yearly): with no device at hand except a YubiKey and the paper sheet,
  rebuild a host from the GitHub mirror, restore Vaultwarden from borg, log in. If any step needs the
  vault, the loop is back.

## Synergies with the planned setup

- **Per-shop mail addresses** (ADR 0011): the Bitwarden username generator creates forwarding aliases
  directly through SimpleLogin or addy.io (API key in the vault); every new shop account gets its own
  alias and password in one step.
- **Free TOTP in the vault**: Vaultwarden does not paywall TOTP; used only for low-value accounts
  (ADR 0007 placement).
- **Passkeys**: the Bitwarden iOS app can act as passkey provider (iOS AutoFill), so passkeys move
  out of iCloud Keychain too; Pocket ID's own passkey stays on the YubiKeys.
- **SSH keys and notes**: Bitwarden stores SSH keys and has an SSH agent in its desktop app: an option
  for non-YubiKey keys (deploy keys you need on a laptop), with the YubiKey keys as the default
  (server support for SSH key items to be checked for 1.37 in the brief).
- **Workstation goal**: on a fresh machine, `rbw` (nixpkgs 1.15) or the official CLI unlocks the vault
  with master password + YubiKey and hands secrets to the home-manager setup: the "pull everything"
  step of the workstation VM.
- **Separation**: agenix stays the store for **machine** secrets (in git, decrypted by hosts);
  Vaultwarden is for **human** secrets. No host reads the vault, and Hermes gets no access.
- **Detection** (ADR 0009): failed logins, new devices and admin panel use go from the log to Loki →
  `#security`; a burst of failed logins also triggers Vaultwarden's own rate limit.
- **Backups** (ADR 0006): Postgres dump + `/var/lib/vaultwarden` (attachments, RSA keys) registered with
  `homelab.backup`; the restore test logs in with a test account and decrypts one item.

## Options considered

| Option | For | Against |
|---|---|---|
| **Vaultwarden, self-hosted** (proposed) | own data, Bitwarden clients, free features, nixpkgs module | high-value target on our server; a reimplementation, less audited than Bitwarden's server |
| Bitwarden cloud (EU) | audited server, no hosting risk | data with a third party (still end-to-end encrypted) |
| iCloud Keychain (today) | built in, no hosting | Apple-only, no Linux/workstation access, no alias integration |
| KeePassXC + a synced file | no server at all | sync conflicts, weaker mobile apps |

## Consequences

- **No SMTP** means no email-based features (emergency access, new-device login mails, email 2FA):
  accepted; new-device events come through `#security` instead. Revisit if emergency access for a
  second person is wanted (then the provider's SMTP with an app password, an egress exception).
- **No push relay** (it needs Bitwarden's push service and egress): clients sync on open and
  periodically, which is enough for one user.
- The iPhone must be on the tailnet to sync (Tailscale on demand); offline copy covers the rest.
- Migration from iCloud Keychain needs a plaintext CSV export: done on the Mac into a RAM disk,
  imported, then deleted; the iCloud entries are removed only after the vault's first restore test.

## Verification

`eval-vaultwarden` (loopback listener, signups off, admin panel off, no egress), a VM test (account
via invitation, login, item round trip, rate limit), smoke section, restore test with the test
account, and the yearly cold-start drill.
