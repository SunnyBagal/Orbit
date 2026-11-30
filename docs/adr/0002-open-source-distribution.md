# ADR-0002: Open-source distribution (deferred)

- Status: Accepted (licence); Deferred (distribution channel)
- Date: 2026-11-30
- Decider: owner (Sunny Bagal)

## Decision

- **Licence: MIT, effective now.** See `LICENSE`.
- **Deferred until there is a usable beta:**
  - Developer ID Application signing, plus notarization (`notarytool`) and stapling, for builds that run on other Macs without Gatekeeper warnings.
  - A Homebrew cask.
  - In-app updates through Sparkle (EdDSA-signed appcast).
- Until then, the only build is a local Apple Development–signed copy in `/Applications` on the owner's Mac.

## Constraint: code adapted from Maccy

Maccy is MIT-licensed ("Copyright (c) 2025 Alex Rodionov", per Maccy `LICENSE` at tag 2.8.0). Any code copied or closely adapted from Maccy must keep Maccy's copyright and licence notice: in the file header and in a `THIRD_PARTY_NOTICES` file. The same applies to any other MIT or BSD dependency we vendor. Prefer reimplementing behaviour from the teardown notes over copying code.

## Consequences

- The repo can be public from day one. The rules in `CLAUDE.md` keep secrets, clipboard content and personal paths out of it.
- Without Developer ID and notarization, other people can't run builds easily until this ADR is revisited.
