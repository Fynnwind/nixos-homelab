# 0011. Mail with a privacy-focused provider, not self-hosted

- Status: accepted (user, R1)
- Date: 2026-11-21

## Context

Mail is the one iCloud piece without a self-hosted answer in the stack. Delivering mail from a home or
VPS IP means reputation management, blocklists and a 24/7 inbound service; a lost mail is worse than a
lost photo upload. The user wants per-shop addresses (anti-spam) and anonymous aliases.

## Decision

- Real mail on `example.org` with a privacy-focused provider. Candidates: mailbox.org (Germany, IMAP,
  works natively in Apple Mail, own domain with catch-all), Proton (end-to-end, includes SimpleLogin,
  but needs Proton Bridge on the Mac and its own app on iOS). Recommendation: mailbox.org.
- Per-shop addresses: a catch-all or alias subdomain at the provider.
- Anonymous aliases: SimpleLogin or addy.io as a service, not self-hosted (replies would again be sent
  from our server).
- The servers send no mail (alerts go through Matrix and ntfy, ADR 0005).

## Consequences

- The MX, SPF, DKIM and DMARC records of `example.org` point at the provider; DNS stays at deSEC.
- Account recovery for the mail provider follows the no-loop rule (ADR 0007): YubiKey, not a mailbox
  inside the stack.

## Verification

DMARC reports (`rua`) for the domain; a yearly check that DKIM keys rotate.
