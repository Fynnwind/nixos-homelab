# 0007. Hardware-backed identity: YubiKeys, no recovery loops

- Status: proposed
- Date: 2026-11-21

## Context

Apps log in through Pocket ID passkeys (S11). SSH uses file keys, agenix decrypts with host keys and
the user's file key, TOTP seeds live in a phone app. The user wants to enable "erase after 10 failed
passcodes" on the iPhone and, long term, rebuild a full workstation from a foreign PC: both require
that nothing important lives only on one device, and that recovery never needs the stack itself.

## Decision

- **Two YubiKeys** (USB-C + NFC), enrolled identically; one carried, one stored apart.
  - FIDO2 passkeys wherever supported (Apple ID requires two keys).
  - OATH TOTP seeds on the keys (Yubico Authenticator) for TOTP-only sites.
  - SSH: resident `ed25519-sk` keys (`verify-required`); `ssh-keygen -K` restores them anywhere.
    Host OpenSSH accepts only `sk-*` keys for the admin user on prod.
  - agenix: each key as an `age-plugin-yubikey` recipient next to the host keys; the file key retires.
  - sudo on prod with `pam_u2f` (touch), not NOPASSWD.
  - Commits signed with the SSH key on the YubiKey; CI and the pre-push hook verify (ADR 0008).
- **No-loop rule**: recovering access needs only things outside the stack: the two keys, a paper
  sheet (borg keys, Matrix recovery key, break-glass codes), a memorised passphrase, the password
  manager. In particular the tailnet login does not go through Pocket ID.
- **Break-glass**: a local console path per host (Hetzner console / physical), `just login-code` for
  Pocket ID, Nextcloud's `/login?direct=1` admin, all written down in the runbook.
- **Later (learning item)**: short-lived SSH user certificates from step-ca (OIDC via Pocket ID, 8 h
  validity), with the YubiKey path as the break-glass that works when step-ca is down.
- **Authenticator app: 2FAS Auth** (open source, works offline; user, 2026-11-21) for TOTP sites
  that are not on the YubiKeys. Its encrypted backup file is kept off the phone and outside the
  password vault (paper sheet location / offline USB), so a lost phone or a lost vault never takes the
  second factor with it. Its browser extension pairs through 2FAS's own servers: not used.
- **Password manager: Vaultwarden** on core, with the loop rules in
  [ADR 0012](0012-vaultwarden.md).

TOTP placement by account value: critical accounts (Apple ID, mail, Tailscale, Hetzner, GitHub,
registrar/deSEC, Vaultwarden itself) use FIDO2 on the YubiKeys; normal accounts TOTP in 2FAS; only
low-value accounts may keep their TOTP inside the vault (one secret then holds both factors).

## Options considered

| Option | For | Against |
|---|---|---|
| **YubiKeys as root of trust** (chosen) | phishing-resistant, portable, survives a phone wipe | €110 for two; enrolment effort |
| Phone authenticator only | free | seeds die with the phone; contradicts wipe-after-10 |
| Pocket ID for everything incl. tailnet | one login | loop: stack down = locked out |
| step-ca certificates only | short-lived credentials | the CA becomes a single point of failure without a fallback |

## Consequences

- A lost key = revoke it everywhere (runbook list of enrolments), enrol a replacement from the spare.
- Re-keying agenix to YubiKey recipients touches every secret (`agenix --rekey`): its own session with
  the user present ([user] touches).

## Verification

Eval test: `AuthorizedKeysFile`/`PubkeyAcceptedAlgorithms` allow only `sk-*` for the admin user on prod;
the runbook drill: restore SSH and agenix access on a fresh machine with only a key and the paper sheet.
