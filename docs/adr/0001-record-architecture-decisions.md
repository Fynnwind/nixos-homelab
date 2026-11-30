# 0001. Record architecture decisions as ADRs

- Status: accepted
- Date: 2026-11-21

## Context

Until R1, decisions lived in three places: the stack plan's D1–D4, session briefs' decision records and
the coordinator's chat. Moving from one lab host to several zoned hosts needs decisions that outlive a
session and can be revisited when the facts change (new measurements, a new upstream release).

## Decision

- Every decision that shapes more than one module or host gets an ADR in `docs/adr/`, using the
  template in the [README](README.md). Decisions local to one module stay in its header comment.
- ADRs are written by the coordinator, start as `proposed`, and become `accepted` or `rejected` only
  with the user's word. A brief cites the ADRs it builds on; a session cannot start on a `proposed` one.
- A changed decision gets a new ADR that supersedes the old one; the old file stays, with its status
  updated.
- The stack plan's D1–D4 stay where they are (historical, already built); new platform decisions go here.

## Consequences

- One more step before a brief, but the reasoning survives the chat that produced it.
- The ADR index doubles as the architecture review checklist at the end of each wave.

## Verification

Wave review (INDEX "Protocols"): every brief of the wave links its ADRs, and none of them is `proposed`.
