---
name: shipgate
description: Run the ship-gate quality gates and push to the protected branch (usually main). Invoke when the user expresses intent to ship, release, or push to the main/protected branch (e.g. "ship it", "go ahead and ship", "sync with GitHub"). On an imperative command, auto-push when all gates pass; on a question or a "not yet", run the gates and report without pushing.
argument-hint: "[off|on|doctor] [--hotfix] [--dry-run] [--audit] [--deep]"
allowed-tools: Bash Read Skill Task
---

# /shipgate

Arguments: $ARGUMENTS

> **Runtime check (do this FIRST):** this skill requires the Ship Gate plugin runtime. If
> `${CLAUDE_PLUGIN_ROOT}` is empty or the file `"${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh"` does
> not exist, STOP and tell the user: this skill was installed as a bare skill (e.g. via skills.sh),
> which does not ship the deterministic runner or the push-block hook: install the full plugin via
> `/plugin marketplace add aksheyw/claude-code-ship-gate` + `/plugin install ship-gate@ship-gate`,
> or clone the repo and run `install-local.sh`. Do NOT improvise the gates without the runner.

You are the ship-gate orchestrator. You run a layered set of gates, then, when every required gate
passes and no gate needs the user's input: write the pass marker and push to the protected branch.
An imperative `/shipgate` (or a natural-language ship command like "ship it") is the authorization; you
still PAUSE for any gate that needs a decision (UAT, a feature-branch merge, a missing test command,
a detected deploy target, or an edge you surface), and a question or a "not yet" runs the gates and
reports WITHOUT pushing.

## Live state
- Branch: !`git rev-parse --abbrev-ref HEAD`
- Status: !`git status --short`
- Protected branch: !`bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" protected-branch . 2>/dev/null || echo main`
- Changed vs protected: !`bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" changed-files . 2>/dev/null`
- Files in this change (coverage denominator): !`bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" changed-files . 2>/dev/null | wc -l | tr -d ' '`
- Project config: !`cat .shipgate.json 2>/dev/null || echo "(none, using auto-detected defaults; suggest /ship-gate:ship-init)"`
- Ship-gate gating: !`bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" status . 2>/dev/null || echo on`
- CI backstop: !`bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" detect . 2>/dev/null | jq -r 'if (.ci|length)>0 then .ci else "none detected, this gate is the only automated check before prod" end' 2>/dev/null || echo unknown`

## Gate tiers (read before running)
- **Deterministic gates** (tests, lint, typecheck, build, secretScan) run via the bundled runner.
  An ENABLED deterministic gate is non-negotiable: never skipped, never "degraded", and a non-zero
  exit STOPS the ship. A gate disabled in config is skipped by the runner (most print a
  `[SKIP] (disabled)` line; a disabled secretScan is omitted from the output).
- **Judgment gates** (codeReview, security, uat, regression) resolve in three tiers:
  **upgrade** (a configured external skill/agent, if installed) → **bundled default** (this plugin's
  own skill/agent) → **manual**. On a missing OPTIONAL upgrade, warn once **per gate** and fall back: 
  never hard-block on a missing optional dependency. A **Block** verdict from a judgment gate STOPS the ship.

## Steps

0. **`off` / `on` (no gates run).** If `$ARGUMENTS` begins with `off`: disable ship-gate for this repo, 
   `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" disable .`, then report "ship-gate disabled for this
   repo: Claude's pushes to the protected branch are no longer gated here. Re-enable with `/shipgate on`." and
   STOP. If `$ARGUMENTS` begins with `on`: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" enable .`, 
   then report "ship-gate re-enabled for this repo." and STOP. Run NO gates in either case. (The runner
   writes/removes a per-repo, untracked sentinel under the repo's git common-dir, **anchored to the repo
   root** so it is correct from any subdirectory and in a linked worktree; the push-block hook reads the
   exact same path, so the change takes effect on the next push. Do NOT write the sentinel with a bare
   `git rev-parse --git-common-dir`, that is CWD-relative and misfires from a subdir.)

0.2. **`doctor` (no gates run, never pushes).** If `$ARGUMENTS` begins with `doctor`: run
   `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" doctor .`, report its output (the config drift it found and
   the fix it proposes), and STOP. Run NO gates, write NO marker, push NOTHING. A `doctor` argument is never a
   ship command.

0.5. **Note if gating is OFF (normal `/shipgate`, no `off`/`on` arg).** If the "Ship-gate gating" line in Live
   state reads `off`: this repo was disabled via `/shipgate off`, tell the user up front: "Note: ship-gate is
   currently OFF for this repo, so the push-block hook will NOT block this push; run `/shipgate on` to re-enable
   enforcement." The gates below still run and report normally; only the hard hook backstop is paused. Continue.

1. **Parse flags** from `$ARGUMENTS`: `--hotfix`, `--dry-run`, `--audit`, `--deep`.

2. **Classify changed files** using `references/scenario-matrix.md` and the project's `scoping` globs
   (docs / ui / logic / security-sensitive / config-infra / test-affecting). Ask the runner whether the change is
   docs-only: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" docs-only .` (exit 0 and `docs-only: yes` = docs-only).
   Do not judge it from the file names yourself: an **instruction file** (`CLAUDE.md`, `AGENTS.md`, a skill, an
   agent or rule file; the list is `scoping.instructions`) ends in `.md` but changes how an AI agent behaves, so
   it counts as code and the runner says `no` and names it. If the change is **docs-only**, skip ALL judgment
   gates: only the deterministic gates and secretScan run, then proceed to the summary. An explicitly requested
   heavy gate (`--audit` / `--deep`) still runs: a typed flag overrides the docs-only shortcut.

3. **Deterministic gates.** Run `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" run`. It prints a per-gate
   [PASS]/[FAIL] line and exits non-zero if any gate fails. On non-zero exit, STOP and report which gate failed
   (from its output). Do not continue, do not write a marker.
   **No silent pass on a missing command:** a clean exit code is NOT sufficient by itself. Scan the output for
   any `[WARN] <gate>: no command detected` line. If an *enabled* gate (especially `tests`) reports
   `[WARN] tests: no command detected`, or any other enabled gate has no command, do NOT treat that gate as
   passed. Per spec §16 ("do not silently pass; user decides"), surface it and require an explicit acknowledgment
   to proceed (or advise setting `gates.tests.command` in `.shipgate.json`). Disabled gates print `[SKIP] ...
   (disabled)` instead and are fine to skip.
   **No silent skip on config drift (the other half of §16):** a `[SKIP] <gate> (disabled)` line is fine, 
   but scan for `[DRIFT]` and `[DRIFT-ACK]` lines too, which mean the gate is disabled while the repo now
   looks like it has that capability (test files, a lint config, a tsconfig, a build script detected where
   there was none when the gate was turned off). These are NOT interchangeable with a plain `[SKIP]`:
   - **`[DRIFT] <gate>: ...`** (no `reason` recorded in `.shipgate.json`): treat this exactly like the
     missing-command case above: PAUSE, surface it, and require an explicit acknowledgment before proceeding
     (or point at `/shipgate doctor`, which proposes a concrete config fix). Do not proceed past it silently,
     this is precisely the gap that let a 20-commit push through a repo with 174 real, unrun tests.
   - **`[DRIFT-ACK] <gate>: ...`** (a `reason` IS recorded on the gate): do NOT pause. Include it verbatim
     in the Gate Status Summary (step 7) so the recorded reason is visible every ship, not buried in a
     commit message from weeks ago, but a dated, conscious decision does not need re-litigating on every
     push. (Argued in DECISIONS.md: pausing on every `[DRIFT-ACK]` would train people to click through the
     line, which is worse than the silent-skip this feature exists to fix.)

4. **Judgment gates**: first honor the config: a gate whose `gates.<gate>.enabled` is `false` in
   `.shipgate.json` is SKIPPED (report `[SKIP] <gate> (disabled in config)`), same as the deterministic
   gates. For the rest, run each only when the scenario matrix says it applies; resolve every one
   upgrade → bundled default → manual (warn once on a missing optional upgrade, then fall back):
   **Receipts (v0.5.11):** call the helper skill with the Skill tool, every time. Reviewing the diff yourself is
   not this gate. The bundled helpers (`ship-review`, `ship-security`) record a receipt when they finish, and
   write-marker in step 9 refuses to bless a push without a receipt for each enabled gate that matches what the
   push sends. Only when a configured `upgrade` skill ran instead of the bundled helper, record its verdict after
   it returns: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" review-receipt . <codeReview|security> <Approve|Warning|Block>`
   (a Block clears any earlier receipt for that gate).
   - **codeReview** (any non-docs code file changed): if `gates.codeReview.upgrade` is set and that
     skill/agent is installed, use it; else invoke the bundled `ship-gate:ship-review` skill (it runs
     `/code-review` plus the distilled checklist); if even `/code-review` is unavailable, fall back to
     the bundled `ship-reviewer` agent via Task. STOP on a **Block** verdict; carry Warnings into the summary.
     **FILE-COVERAGE REQUIREMENT: a review that skipped files is not a passed gate.** Before accepting any
     codeReview verdict, get the deterministic manifest:
     `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" changed-files .`: one path per line, computed in
     bash from git, NOT from your reading of the diff. That list is the denominator. The reviewer must
     account for **every** path on it: either reviewed, or explicitly classified as needing no review (a
     lockfile, a generated file, a pure rename, a binary asset) **with the reason stated**. A whole folder may be
     classified at once (archived records, for example) with one reason that covers every path in it. Report coverage
     as `N/M files` in the summary. If any path is unaccounted for, the gate is **INCOMPLETE, not passed**:
     say which files were missed, review those specifically, and only then accept the verdict. Never
     accept "looks good overall" over a subset of a large changeset: that is the failure this exists to
     stop. (A docs-only change skips judgment gates entirely per step 2, so this does not apply there.) An
     instruction file named by `docs-only` is code for this purpose: review it, never classify it as needing none.
   - **security** (any code/config/dependency file changed; use the **deeper** checklist when a
     `scoping.security` path is touched): if `gates.security.upgrade` is installed, use it; else invoke
     the bundled `ship-gate:ship-security` skill (self-contained checklist; opportunistically also run
     `/security-review` if present). STOP on a **Block** verdict.
   - **uat** (per the confidence table in `references/scenario-matrix.md`: ui → required, hooks/contexts
     logic → recommended, lib/api → optional, analytics/docs → skip): when required or recommended,
     invoke `gates.uat.skill` (default `/verify`, plus `/run` to exercise the app) or ask for manual
     confirmation. The USER makes the final call on whether UAT is satisfied.
   - **regression** (only if `regression.enabled` AND the change is test-affecting): the `regression` gate is
     an **advisory strategy pointer**, not a deterministic check: invoke the configured `regression.skill`
     (`ai-regression-testing` by default) for regression-testing *guidance*. It surfaces strategy; it does NOT
     run a pass/fail suite and never blocks the ship on its own. For mechanical regression tests you want
     actually executed, wire them into `gates.tests.command` as `when`-conditional suites. Off by default: 
     skip silently when disabled.

5. **Heavy gates.**
   - If `--audit`: run `/deep-review` applying `references/audit-checklist.md` (or
     `heavyGates.audit.upgrade` if that skill is installed): a whole-codebase systemic sweep.
   - If `--deep`: run `/deep-review` applying `references/deep-review-lenses.md` (or
     `heavyGates.deep.upgrade` if installed): the iterative 14-lens pass over the diff.
   - **Fallback (never silently skip an explicitly requested heavy gate):** if a requested
     `--audit`/`--deep` cannot resolve `/deep-review` AND no matching `heavyGates.*.upgrade` is installed,
     warn once and apply the bundled checklist DIRECTLY: Read `references/audit-checklist.md` (for `--audit`)
     or `references/deep-review-lenses.md` (for `--deep`) and apply it to the diff yourself.
   - If neither flag is set but a `heavyGates.*.suggestWhen` heuristic fires (thresholds in
     `references/scenario-matrix.md`: e.g. filesChanged/areasChanged/riskyPaths for audit;
     diffLines/riskyPaths/release for deep), SUGGEST running it and let the user decide. Do not force it.

6. **`--hotfix`:** skip the gates in `hotfix.skipGates` (uat, regression, audit, deep); KEEP tests,
   codeReview, secretScan, **and security** (only uat/regression/audit/deep, the `hotfix.skipGates` set,
   are skipped). Note the skipped gates for the DECISIONS.md entry written in step 10.

7. **Gate Status Summary.** Print every gate with its outcome. Status tags are ASCII only:
   `[PASS]` pass / `[FAIL]` fail / `[SKIP]` skipped + why / `[USER]` user-decided / `[WARN]` warning carried
   forward. Then the branch and deploy target. Show `regression`'s real status (never hard-code `[SKIP]`), and
   keep `audit / deep` on their own opt-in line:
   ```
   ## Ship Gate Summary
   [PASS] tests: <result>
   [PASS] lint / typecheck / build: <result, "skipped (disabled)", or "DRIFT-ACK: disabled (reason: ...)">
   [PASS] secretScan: clean
   [PASS] codeReview: <verdict>, coverage <N>/<M> files (resolved via: <upgrade|ship-review|manual>)
   [PASS] security: <verdict> (resolved via: <upgrade|ship-security|manual>)
   [USER] uat: <confidence>% UI impact, user decision: <required|skipped>
   <[PASS]|[FAIL]|[SKIP]> regression: <ran: result | skipped: disabled | skipped: not test-affecting>
   <[PASS]|[FAIL]|[SKIP]> audit / deep: <ran | not requested>
   Branch: <branch>   Target: origin/<protected-branch>
   ```
   If `--dry-run`, or a QUESTION/NEGATION invoked this ("should we ship?", "is this ready?", "don't ship yet"): 
   STOP HERE: report the summary, do not write a marker, do not push.

8. **Decide whether to push: auto-push on green; the imperative command IS the authorization.** A typed
   `/shipgate` (or a natural-language ship command) authorizes the push: there is NO separate final "Ready to
   push? y/n". Auto-push removes ONLY that rubber-stamp: it NEVER skips a question a gate genuinely needs.
   STOP or PAUSE here when any of these is outstanding:
   - `--dry-run`, OR a QUESTION/NEGATION invoked this ("should we ship?", "is this ready?", "don't ship yet") → report, never push.
   - **Any deterministic gate FAILED, or codeReview/security returned Block** → STOP, report, no push.
   - **UAT required/recommended and not yet satisfied** → PAUSE; the USER makes the final call.
   - **A missing/ambiguous test command** (a `[WARN] … no command detected` on an enabled gate) → PAUSE for an
     explicit acknowledgment (per step 3: never silently pass).
   - **codeReview coverage is incomplete** (a path from `changed-files` neither reviewed nor explicitly
     classified as needing none) → the gate is NOT passed; review the missed files before proceeding.
   - **A `[DRIFT]` line with no recorded reason** (a disabled gate, capability now detected) → PAUSE for an
     explicit acknowledgment, same as the missing-command case (per step 3). A `[DRIFT-ACK]` line (reason
     recorded) does NOT pause: carry it into the summary and proceed.
   - **Merge guard** (feature branch, pending commits, gates not fully passed) → PAUSE for an explicit "yes".
   - **A heavy-gate `suggestWhen` heuristic fired** → suggest it and let the user decide.
   - **Any genuine edge you surface** that the configured gates do not formally cover → raise it and wait.
   When every REQUIRED gate passed and NO pause above is outstanding, proceed straight to step 9: no separate
   confirmation. This SUPERSEDES the v1 "never push automatically; confirm first" rule: only code that passed
   every required gate can be pushed, and the push-block hook still backstops any ungated push, so the blast
   radius of a misread is bounded to already-gated code.

9. **Integrate + push (on green; auto-merge included), in this order so the marker matches the pushed commit.**
   - **HARD RULE: `write-marker` and the `git push` MUST be TWO SEPARATE Bash tool calls. NEVER combine them in one command (no `… write-marker … && git push …`).** The push-block hook is a *PreToolUse* hook: it reads the pass marker BEFORE the command runs, so a marker written in the SAME command has not taken effect yet and the push is rejected ("pass is for a different commit"). The bullets below are deliberately separate calls for exactly this reason.
   Use the resolved **protected branch** (the `protected-branch` from Live state) everywhere below.
   - **CI before merge (only when `gates.ci.enabled` is `true` in `.shipgate.json`; otherwise skip this bullet).**
     The build server must pass on the exact content you ship before it reaches `<protected>`. Every git command
     below is its own Bash call (the push-block hook judges each push on its own).
     - **On a feature branch:** run `git fetch origin <protected>`. For each of `origin/<protected>` and `<protected>`, if
       `git merge-base --is-ancestor <it> HEAD` fails, run `git merge --no-edit <it>` on the branch (a conflict HALTS, P8-8),
       so the merge below changes no file. Then
       `git push origin <branch>`, then `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" ci-wait . <branch>`.
     - **On `<protected>` itself** (commits not on origin yet): CI can only see a pushed branch, so make a throwaway one:
       `git switch -c shipgate-ci/<first 12 chars of HEAD>`, then `git push origin shipgate-ci/<same>`, then
       `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" ci-wait . shipgate-ci/<same>`, then
       `git push origin --delete shipgate-ci/<same>`, then `git switch <protected>` and `git branch -D shipgate-ci/<same>`.
       Do this clean-up whatever `ci-wait` returned, BEFORE you stop or report, so the user is never left on the
       throwaway branch.
     - `ci-wait` waits (up to `gates.ci.timeoutMinutes`, default 20) for every GitHub Actions run on that commit. A CI
       failure **STOPS the ship**: report the failed run's link and do not merge. "still running" at the limit: run
       `ci-wait` once more (on the throwaway path, before the clean-up). "no CI run found": the workflow does not run on that branch; stop and tell the user.
     Then continue below. A merge of an up-to-date branch changes no file, so the CI receipt still matches.
   - **If on a feature branch (auto-merge: P8-9):** run the **merge guard**, `git log <protected>..<branch> --oneline`.
     If there are pending commits AND not all gates passed, PAUSE EXPLICITLY:
     `[WARN] MERGE GUARD: N commits pending; gates not fully passed: [list]; pushing to <protected> may deploy to
     production. Approve? (yes/no)`, and wait for an explicit "yes". Never merge silently. Then
     `git checkout <protected> && git pull origin <protected> && git merge --no-ff <branch> -m "..."`. Merging is
     part of shipping (the imperative authorized it), but **any git-operation failure HALTS and reports (P8-8):
     a merge conflict, a failed `git pull`, or a rejected / non-fast-forward push → STOP with the exact failure;
     never leave a conflicted or partial state, never `--force`.** HEAD is now the merge commit.
   - **Write the marker now** (every REQUIRED gate passed: the only way we reach here):
     `bash "${CLAUDE_PLUGIN_ROOT}/scripts/ship-gate.sh" write-marker . <hotfix-bool>` (`true` under `--hotfix`, else
     `false`). It first re-runs the secret scan on the exact commits the push will send; if that exits non-zero, **STOP, report it, and do not push** (no marker is written). Exit 4 means a review receipt is missing or the code changed after the review: run the helper skill it names (Skill tool) on the current change, then run write-marker again, at most twice. Never record a receipt by hand for a review that did not run. Exit 5 means CI has not passed on this exact content (for example `<protected>` moved during the wait): redo the CI-before-merge bullet on the current content, at most once more. Never write the CI receipt by hand. It then records the **resolved protected branch + that branch's tip commit** (the commit a
     `git push origin <protected>` will land: NOT the checked-out HEAD), in the repo's **shared (common)
     git-dir**, so the push-block hook honors it from any linked worktree. On `<protected>` directly its tip
     is HEAD; after a feature-branch merge its tip is the merge commit: either way the marker matches the
     pushed commit. **Always write the marker here**: even if this repo's ship-gate is OFF via `/shipgate off`
     (the hook would allow the push without a marker in that case, but writing it anyway keeps gating correct
     the moment `/shipgate on` is run). Never skip the marker.
   - **Linked-worktree caveat:** the merge sub-step's `git checkout <protected>` fails if `<protected>` is
     checked out in another worktree. If `<protected>` was already integrated in the primary checkout (the
     common worktree-ship case), SKIP the checkout+merge here: `write-marker` records `<protected>`'s tip
     and `git push origin <protected>` proceeds (the marker is common-dir + commit-keyed, so the worktree's
     push is honored). If integration is still needed, do it from the primary checkout, then write the marker.
   - **Deploy-target confirm (the one place auto-push still asks):** if a deploy target was detected
     (`deploy.warnOnPush`, or the runner's `detect` reports one), pushing to `<protected>` likely triggers a
     production deploy: a consequence the gates never evaluated. Print `[CONFIRM] deploy target detected, 
     pushing <protected> may trigger a production deploy. Proceed? (yes/no)` and wait for "yes" before pushing.
   - `git push origin <protected>`. If the push is rejected (non-fast-forward), HALT and report: do not `--force`
     (P8-8). Then, if a feature branch was merged, offer to delete it.
   - **If the push-block hook blocks the push, recover on your own (v0.5.10).** Every block says what it saw, why,
     and ends with `Next step:`. Inside this ship command, follow it without asking the user:
     - `this command runs 'git <x>' in the same command as a push`: run the `git <x>` part on its own, then the SAME push on
       its own, unchanged (same remote, same flags). If that push is allowed, you are done. If it is blocked, handle
       that block by the cases here.
     - `pass is for a different commit` or `pass expired`: the tip changed or the pass is old. Go back to **step 2**
       (classify the files again: the new commits may not be docs-only) and run every gate again on the new tip.
       One push then carries the commits already checked and the new ones.
     - `Next step: if this push was meant for origin, push with: git push origin <protected>`: only when this ship
       was meant for origin, which is the normal case. Never drop a `--dry-run` or change the destination of a push
       the user asked for: stop and ask instead.
     - `Next step: none automatic` or `stop and ask`: stop and ask the user.
     At most two recoveries per ship command, counted across re-runs. If the same block comes back, or a gate now
     needs the user's decision, stop and report the block word for word. Never get past the hook any other way: no
     `SHIPGATE_DISABLE`, no `/shipgate off`, no marker written by hand or outside step 9 after every gate passed.

10. **Post-ship.** Verify the push succeeded (`git status`, confirm HEAD is on the remote). On a
    `--hotfix`, append the entry below to `DECISIONS.md`. If the project keeps session handoff notes,
    update them. Report the final state.

## Hotfix DECISIONS.md entry
```
## [YYYY-MM-DD] Hotfix: <description>
**Context:** <what was broken>
**Decision:** Fast-shipped with reduced gates, skipped: uat, regression, audit, deep (kept: tests, code review, security, secret scan)
**Consequences:** Run full regression/UAT next session to verify no side effects
```
