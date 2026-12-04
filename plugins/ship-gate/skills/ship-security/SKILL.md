---
name: ship-security
description: Ship Gate security gate, applies the distilled security checklist to the diff; optionally augments with /security-review.
user-invocable: true
---

# Ship Security

1. Apply `references/security-checklist.md` to the changed files (the checklist IS the gate).
2. If available, also invoke `/security-review` for an Anthropic-maintained diff pass and merge findings.
3. Go deeper on files matching the project's security scoping globs (auth, payments, rules, migrations, env, deps).
4. Emit **Block** (any CRITICAL/HIGH) / **Warning** / **Approve** + findings. Do not push.
5. **Record the verdict**, from the repo root, whatever it is:
   `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" review-receipt . security <Approve|Warning|Block>`.
   `/shipgate`'s write-marker refuses to bless a push without an Approve or Warning receipt. A Block records nothing
   and clears any earlier receipt for this gate: the ship stops.
