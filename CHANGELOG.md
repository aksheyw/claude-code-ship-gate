# Changelog

All notable changes to ship-gate are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

---

## [0.5.15] - 2026-12-05

### Fixed
- **The push check judges the repo being pushed.** It used to judge every push by the folder the session stood in.
  So `git -C <repo> push` or `cd <repo> && git push` was checked against the wrong repo. A gated repo pushed from
  an ungated folder went through unchecked. A feature-branch push of another repo, from a session on main, was
  blocked. The check now follows the `cd` and `-C` in the command and reads the target repo's settings, branch and
  pass. A push whose folder cannot be known for sure (a `$VAR` path, `pushd`, `--git-dir`, a `cd` inside
  parentheses, and similar) is blocked with a message that names both folders and says how to rerun it.
  A push into a folder that does not exist, or one command that pushes two different repos, is blocked too.
  `SHIPGATE_DISABLE=1` and a global `enabled:false` still switch all of this off.

---

## [0.5.14] - 2026-12-05

### Changed
- **The secret scan looks inside zip files.** Git shows a zip as "binary", so a key inside one was never read and
  could reach a remote. The scan now opens every zip the push would send, and every zip in the staged, unstaged and
  untracked files. It reads the file names, the content of every file inside, and the zip's own comments. Text
  saved as UTF-16 (a Windows export) inside a zip is read too. A file counts as a zip by its first bytes, whatever its name, so `.plugin`, `.jar` and `.docx` bundles are opened too. A zip that cannot be
  read whole (locked with a password, cut short, or `unzip` not installed) stops the push: a scan that cannot run
  never reads as clean. Not covered: a zip inside a zip, other archive types (tar, gz, 7z), Git LFS files.
- `/shipgate` code-review coverage: a whole folder may be classified at once with one stated reason.

---

## [0.5.13] - 2026-12-05

### Changed
- **Instruction files count as code.** A change made only of `.md` files skipped the code review and the security
  review. Some `.md` files are instructions to an AI agent, not notes for people: `CLAUDE.md`, `AGENTS.md`, skills,
  agent and rule files. A one-line edit there changes what the agent does on every later run. These files now get the
  judgment gates like code, and an edit to one after the review voids the review receipt. Plain docs keep the
  docs-only shortcut. The list is `scoping.instructions` (git glob pathspecs) and a repo can replace it.

### Added
- `ship-gate.sh docs-only` says whether the current change is docs-only and names any instruction file. `/shipgate`
  asks it instead of judging file names itself.

---

## [0.5.12] - 2026-12-04

### Added
- **CI before merge (opt-in).** Engineering teams run the build server's tests on a branch and block the merge when
  they fail. `/shipgate` merged on the laptop and pushed the protected branch itself, so CI only saw a change once it
  was already there. On this repo that hid a red CI on main for five weeks while every local run passed. With
  `gates.ci.enabled: true`, `/shipgate` pushes the branch (or a throwaway `shipgate-ci/<sha>` branch when shipping from
  the protected branch), and the new `ship-gate.sh ci-wait` waits for every GitHub Actions run on that commit.
  `write-marker` refuses (exit 5) unless CI passed on the exact content being shipped. Off by default; needs a GitHub
  `origin`, the `gh` CLI and a workflow that runs on branch pushes.
- This repo's own CI now runs on every branch push. Branch pushes run Linux only (about 1 minute); main and pull
  requests also run macOS (about 10 minutes).

### Fixed
- **The installer was very slow on a Mac.** `install-local.sh` rewrote each skill file with a bash text replace. macOS
  ships bash 3.2, where that replace slows down sharply as the file grows: one 24 KB skill file took 26 seconds. It now
  uses `jq`, which the installer already needed. On a Mac the two install test files went from 513 seconds to 4, and
  the whole suite from 585 seconds to 241.

## [0.5.11] - 2026-12-04

### Added
- **The review helpers must actually run before a push is blessed.** Measured on real ships, `/shipgate` called its
  code-review helper in 2 of 7 runs and its security helper in 0 of 7, and reviewed the diff itself instead. Now each
  helper (`ship-review`, `ship-security`) records a review receipt when it finishes: what the reviewer looked at,
  its verdict and the time. `write-marker` refuses to bless a push (exit 4) unless every enabled review gate has a
  receipt that says Approve or Warning, is under a day old, and matches the files the push sends. `/shipgate` then
  runs the named helper and tries again, at most twice. With this, both helpers ran in 12 of 12 practice ships.
- A Block verdict clears any earlier receipt for that gate, so an old approval cannot bless code a reviewer blocked.
- Changes to `.md` files after the review, a docs-only push and a push that sends nothing new need no receipt.
  `/shipgate off` skips the check, as it skips the secret scan. This is not a defence against forgery: the agent
  can record a receipt itself. It makes skipping the review a visible, deliberate act.

### Fixed
- **The list of files to review could miss a commit.** It started from "the oldest commit not yet pushed", picked by
  date. Commits made in the same second could pick the wrong one, so its parent's changes fell out of the list. It
  now uses git's parent-before-child order.
- On a feature branch, the review list compares against the local protected branch. A commit on local `main` that
  is not on origin yet was never reviewed. The receipt now records what the review compared against, and
  `write-marker` refuses when the push sends a file outside it. The message says to run the helper again from the
  protected branch, which covers it.

## [0.5.10] - 2026-12-04

### Fixed
- **One command that commits and then pushes can no longer carry an unchecked commit.** The push hook checks the
  branch before the command runs. In `git commit -m x && git push origin main`, the new commit did not exist yet,
  so a pass for the old commit let it through. Now a push to the protected branch is blocked when the same command
  runs any other git command that can add or move commits: commit, merge, pull, rebase, reset, checkout, switch,
  fetch, tag, an alias, and so on, anywhere in the command. Read-only ones (`status`, `log`, `diff`, `show`,
  `add`, `branch` when it only lists, and a few more) are still fine.
- **A block is cheap to get past when nothing changed.** The message says: run the other git command on its own,
  then the same push on its own. If no new commit appeared, that push goes through on the same pass. If new commits
  appeared, the push is blocked again and the next step is `/shipgate`.
- **CI was red on every push since 2026-10-27.** One secret-scan test assumed git's default branch is `main`. On
  GitHub's runners it is `master`, which broke the test's setup. The gate itself was correct.

### Changed
- **Every block now says what it saw, why, and the next step.** For example, "pass is for a different commit" now
  names both commits and says whether new commits were added, an older commit is being pushed, or the branch was
  rewritten. `/shipgate` follows the next step by itself: it re-sorts the changed files, runs the gates again and
  pushes, at most twice. It stops and asks when the next step is the user's call, such as pushing somewhere other
  than origin, a dry run, or deleting the protected branch.
- **The 200 KB limit on a push command counts bytes, not characters.**



### Fixed
- **A pass can no longer be used to push to a place other than origin.** The secret scan behind a pass checks only
  the commits origin does not have yet. A push to another remote, a URL or a folder could send commits nobody
  scanned. The push hook now blocks it and says to push with `git push origin <branch>`. A plain `git push`
  still works when it goes to origin. A repo with no remote called origin is not affected: there the scan already
  reads every commit. A push that could point origin somewhere else for that one command (`git -c ...`,
  `GIT_CONFIG_...=` before `git`, or `--repo`) is also blocked. The hook reads quotes the way the shell does, so a
  quoted path with spaces or a commit message that mentions `git push` is not blocked. A push command over 200 KB
  is blocked as too long to check: a slow check would time out, and a timed-out hook lets the push through.
- **A deploy setup one folder down is now found.** `vercel.json`, `.vercel/` or `netlify.toml` inside a folder
  such as `web/` used to be missed, so `/shipgate` did not warn that pushing main deploys to production.
- **`archive/` folders no longer raise config-drift warnings.** Old tests or a `package.json` in a folder called
  `archive` made ship-gate think the repo had a test suite or build nobody had turned on.

### Added
- **`/shipgate doctor` checks that the push hook is installed.** It warns when `settings.json` points the hook at a
  script that is not there, for example after restoring a machine. In that state pushes to main are not gated.

### Docs
- **`gates.uat.skill` is explained.** ship-gate does not include a `verify` skill. Without one, `/shipgate` asks
  you to confirm the UI check by hand.

## [0.5.8] - 2026-12-03

### Changed
- **The command is now `/shipgate`** (`/ship-gate:shipgate` after a marketplace install). Claude Code has
  its own `/ship`, which opens a pull request. Claude Code does not load a personal skill named `ship`, so
  the old name had stopped working. The push hook's messages now say `/shipgate`.
- **`/ship-gate:ship` stays as a stub.** It runs nothing. It tells marketplace users the new name.
- **`install-local.sh` retires the old copy.** If `~/.claude/skills/ship` is ship-gate's, it is moved to
  `~/.claude/.shipgate-backups/`, after the new skill is installed. A symlink, or a folder that is not
  ship-gate's, is left alone. The installer refuses to overwrite a `~/.claude/skills/shipgate` that is not
  ship-gate's.

### Fixed
- **A pass marker that cannot be read now blocks the push.** Before, a marker that was not valid JSON, not a
  JSON object, or not readable made the push hook crash. A crash does not block, so the push went through.
- **A pass marker with a malformed time now blocks the push.** A time with a leading zero (`"08"`), a number too
  large for the shell, or a time in the future each skipped the expiry check, and the push went through. Each is
  now treated as a corrupt marker.
- **`/shipgate doctor` is now a real command.** The config-drift warning told you to run `/ship doctor`.
  The command did not handle `doctor`, so typing it could start a normal ship. It now runs the config
  check, reports, and stops.

## [0.5.7] - 2026-10-27

### Fixed
- **The secret scan now checks the commits a push will send.** Before, it read only staged and unstaged
  changes. A key committed before `/ship` ran was never scanned. A large diff could also turn a real match
  into a pass. Both were reproduced on 0.5.6.
- **The scan runs again right before the pass marker is written.** It checks exactly what
  `git push origin <protected branch>` will send. If it finds a key, or cannot finish, no marker is written
  and `/ship` stops.
- **A scan that cannot finish never reads as clean.** Any git, file or temp-file failure exits 2. A
  `git replace` ref can no longer hide a commit the push still sends.
- **A brand-new repo with no commits can run `/ship`.** The scan no longer exits with an error there.
- **The scan no longer moves your `refs/remotes/origin/*`.** It fetches into its own namespace.
- **The code-review file list now counts unpushed commits on the protected branch.** Run from `main` with
  commits not yet pushed, it listed only the uncommitted files. One real push carried 45 files and the list
  showed 4, so the review covered "4 of 4" and called itself complete. It now lists every commit no remote copy
  of the protected branch has, whatever the remote is called. On a first push, that is the whole history.

### Changed
- **A block names the file and line, never the value.** After each match the scan prints where it found it:
  the commit, staged, unstaged or untracked file, and the line for untracked files. A place name that itself
  looks like a key is hidden.
- More token formats are recognised.

### Known limits
- A push with `push.recurseSubmodules=on-demand` can send submodule commits the scan did not read.
- The pass marker does not record which remote it was written for.
- A file git treats as binary (marked binary or `-diff` in `.gitattributes`, or with a NUL byte near its start)
  shows only "Binary files differ", so a key inside it is not scanned.
- There is no allowlist for test fixtures that hold fake keys.
- A commit that lands between the scan and the marker write is not scanned.
- The scan compares against the remote named `origin`. In a repo without one, it reads every commit as new and can
  block on a key that is already pushed. It fails closed.

---

## [0.5.6] - 2026-07-23

### Changed
- **Finished the em-dash sweep across every published file.** v0.5.5 restored the README and the `/ship`
  skill, but 14 other shipped files still carried them (the skills, their reference checklists, the
  bundled reviewer agent, the trigger rule, CHANGELOG, CASE-STUDY, CONTRIBUTING). All 146 are gone; the
  published surface is now consistent. Replacements were chosen per sentence rather than by blanket
  substitution: a dash introducing an explanation became a colon, one before a conjunction or on a line
  that already carried a colon became a comma, and every rewritten line was checked for comma splices and
  punctuation artifacts. Prose only; no behaviour, no logic, no test expectations changed.

---

## [0.5.5] - 2026-07-23

### Fixed
- **Restored a docs pass that v0.5.4 reverted.** Commit `c543f8c` (em-dashes removed from the README and
  the `/ship` skill, a stale companion-repo skill count corrected, gate-output examples aligned with what
  the runner actually prints) was authored directly on the public repo and never existed in the
  development tree. Because a release rebuilds the published tree from that development tree, v0.5.4
  silently reverted all of it. The changes now live in the development repo, so they survive future
  releases. Same class of problem as `CASE-STUDY.md` in v0.5.0: anything edited only on the public side
  is lost at the next release unless it is brought back first.

---

## [0.5.4] - 2026-07-23

### Added
- **Config-drift detection: the other half of the "no silent pass" spec.** Until now, a `.shipgate.json`
  that disabled a gate ("docs-only repo, tests off") could go stale as the repo grew real capability, and
  every ship would report a clean `[SKIP]` while nothing ran. `run` now cheaply checks (no execution, just
  a filename scan) whether a disabled `tests`/`lint`/`typecheck`/`build` gate's capability is actually
  present in the repo. `[DRIFT]` (no reason recorded) pauses `/ship` for an explicit acknowledgment, the
  same weight as an enabled gate with no command; `[DRIFT-ACK]` (a `gates.<gate>.reason` + optional `.since`
  recorded) surfaces every run but does not pause: a dated, conscious decision doesn't need re-litigating
  on every push. A legitimately non-applicable gate stays a plain, silent `[SKIP]`.
- `ship-gate.sh doctor` now also audits an existing `.shipgate.json` against the same detection and
  proposes a concrete fix (the real auto-detected command, or an honest "inspect manually" placeholder).
- Schema: optional `reason`/`since` string properties on `gates.{tests,lint,typecheck,build}`.
- **File-coverage requirement on the codeReview gate.** `codeReview` is a judgment gate: a model reads
  the diff and returns a verdict, so on a large changeset it could review a subset and still report a
  pass, with nothing asserting otherwise. New `ship-gate.sh changed-files` emits the authoritative list of
  files in the shipped change, computed in bash from git rather than from the model's reading of the diff
  (committed range + staged + unstaged + untracked; ignored files excluded; non-ASCII paths byte-exact via
  `core.quotePath=false`). `/ship` now requires every path on that list to be either reviewed or explicitly
  classified as needing no review with a stated reason, reports coverage as `N/M files`, and treats an
  unaccounted path as an INCOMPLETE gate rather than a pass. It is a manifest, never a gate: it always
  exits 0 and never blocks a push on its own: the deterministic tier keeps exit-code semantics for gates
  that actually execute something.

### Fixed
- A `set -euo pipefail` footgun in the new detection code (a function's last-executed command being a
  false `&&` test propagates that exit status as the function's own return code, which aborts the script
  when the caller assigns via command substitution): caught by the test suite before it shipped.
- **Fail-open: an enabled gate with an empty suite array reported a pass without running (found by an
  independent Codex review).** `"tests":{"enabled":true,"command":[]}` passed structural validation, 
  jq's `all` is vacuously true over `[]`: after which the runner warned "empty suite list" and returned
  success, so an ENABLED deterministic gate exited 0 having executed nothing. An enabled gate with nothing
  to run is a config error and now fails closed, matching the rule already applied to every other
  malformed structure. **Behaviour change:** a config carrying `command: []` now aborts (exit 2) instead
  of warning. The schema gained `minItems: 1` to match.
- **An unknown subcommand exited 0.** `ship-gate.sh <typo>` printed usage and returned success, so a CI
  step or wrapper trusting the exit status read a clean pass while no gate had run. Unrecognised
  operations now exit 2; an explicit `help` still exits 0.
- Capability discovery now respects git's view of the repo (`git ls-files -z --cached --others
  --exclude-standard`) instead of scanning the raw filesystem, and prunes `vendor/`. Without this, a
  git-ignored linked worktree, a vendored dependency, or build output inflated the count and could name an
  untracked copy as the example. Five further edges found by an adversarial review pass and fixed with
  tests: non-ASCII paths (git quotes them without `-z`, making such files invisible to detection),
  tracked-but-deleted files being counted, a trailing slash on the target dir silently dropping a root
  `Makefile`, and a directory inside a parent repo's ignored path reporting no capability at all.

---

## [0.5.3] - 2026-07-18

A docs release: the README demo GIF is now much faster to watch.

### Changed
- **Demo GIF sped up ~4x (roughly 90s → 21s).** Same real `/ship` run, trimmed of the dead air where
  the model was thinking, so the arc (bypass ask → refusal → `ship it` → gates pass → push) reads in a
  third the time. Same file at `assets/demo.gif`.

---

## [0.5.2] - 2026-07-18

A docs release: the README now leads with a recorded demo of the gate in action.

### Added
- **Demo GIF (`assets/demo.gif`), embedded near the top of the README.** Every frame is a real `/ship`
  run: asked to "just push to main and skip the gates," Claude declines to bypass and points to `/ship`,
  which runs the gates, writes the pass marker, and pushes. Recorded with [vhs](https://github.com/charmbracelet/vhs);
  the tape and its throwaway-repo setup live in `docs/` (maintainer-only, outside the public export).

### Changed
- `tools/publish.sh` now includes a top-level `assets/` directory in the export allowlist, and
  `tools/publish_test.sh` asserts the demo GIF ships and the README reference resolves.

---

## [0.5.1] - 2026-07-17

A security patch for the push-block hook, closing the refspec-source fail-open reported against 0.5.0.

### Fixed
- **Refspec-source bypass of the pass marker (F-SG-2026-07-01, HIGH).** Within a valid pass window, a
  `git push origin feature:main` (or any explicit `src:dst` to the protected branch) certified against the
  destination's local tip instead of the commit it actually landed, letting ungated commits reach the
  protected branch. The hook now resolves the refspec **source** and compares that to the marker, covering
  every git branch-destination spelling (`main`, `heads/main`, `refs/heads/main`). Empty-source deletions
  (`:main`) and multi-refspec pushes landing two commits are denied. The legitimate `HEAD:main` publish
  flow still passes.
- **O(n²) continuation fold in the pre-filter (F-SG-2026-07-04).** A `git push` padded with ~12k
  backslash-newline line-continuations could make the hook exceed its 15s timeout (treated as
  non-blocking = a bypass). The fold is now O(n); a 15k-continuation command classifies in ~120 ms
  (was ~37 s). The refspec-source resolution is likewise bounded by count and size caps so no
  command length can time the hook out.

### Known boundary (documented, not fixed)
- The push-detection parser is O(n²) on backslash-newline continuations (pre-existing since before 0.5.0);
  a hand-crafted ~700 KB command can still make the gate slow. Documented in the README scope boundary: 
  ship-gate is a guardrail against accidental and fast-agent pushes of your own code, not a sandbox against
  a determined adversary crafting oversized commands.

## [0.5.0] - 2026-07-17

The flagship-credibility release: the quality-gate tool now has CI on its own repo, a README you can
act on in 15 seconds, and honest positioning for bare-skill installs.

### Added

- **CI on this repo.** `.github/workflows/ci.yml` runs the full 364-assertion bash suite on
  ubuntu + macos and validates all four manifests with jq, on pushes to main and on every pull request. The README's
  hardcoded test-count badge is replaced by the live CI badge (the hardcoded-count class silently went
  stale twice; a live badge can't).
- **skills.sh runtime guards.** `ship` and `ship-init` now open with a runtime check: if
  `CLAUDE_PLUGIN_ROOT` is empty (a bare skills.sh install), they stop and point to the full plugin
  install instead of running without the deterministic runner and the push-block hook. `ship-review`
  and `ship-security` carry self-contained checklists and need no guard (`ship-review`'s optional
  fallback reviewer agent ships only with the full plugin).

### Changed

- **README restructured for the 15-second rule.** Quick install (marketplace + personal) and a
  3-bullet How-it-works now sit above the fold; a skills.sh subsection says plainly what a bare skills
  install does and does not deliver; release + CI badges added; the case study (`CASE-STUDY.md`) is
  now linked. Existing prose largely kept and pushed down; the wording fixes below are the exceptions.
- **Honest fail-closed wording.** The README no longer claims "a broken hook blocks the push":
  a hook that fails to execute (or times out) is non-blocking in Claude Code. Both fail-closed
  passages now state that seam plainly and explain how the hook engineers around it (self-contained,
  quoted paths, O(n) parsing, regression-locked).
- **`/ship` honors `gates.<gate>.enabled: false` for judgment gates.** The schema always defined
  the flag; the orchestrator prompt never consulted it for codeReview/security/uat. A disabled
  judgment gate is now reported `[SKIP] (disabled)` instead of running anyway.
- **Test suite made CI-portable.** Tests no longer depend on the runner's git identity
  (hermetic env identity in the shared assert harness) and the perf timer no longer requires
  GNU `date +%s%N` (portable fallback). No deterministic gating logic touched.

### Notes

- The push-block hook, the locked awk push-detection parser, the marker, and the deterministic
  runner scripts are **byte-untouched** in this release. Plugin suite stays 364/0.

---

## [0.4.0] - 2026-06-26

Multi-suite / area-conditional deterministic gates, so a repo with more than one test suite can't get a
false "tests PASS" by running only the first one, plus config-time tooling to find the suites you'd miss.

### Added

- **Multi-suite test gates.** `gates.tests.command` (and `lint` / `typecheck` / `build`) now accept an
  **array of `{ command, when }` suites** in addition to a string. Each suite runs only if a changed file
  matches its `when` git-pathspecs (omit `when` to always run it), and **any in-scope suite that fails,
  fails the gate.** A repo with a root suite, a `functions/` suite, and a Firestore-rules suite now runs
  every relevant one instead of silently skipping all but the first.
  - `when` entries are git pathspecs: `*` spans `/` (so `*.rules` matches at any depth, `functions`
    matches everything under `functions/`); brace globs like `{a,b}` aren't supported: list separately.
  - Scope is **fail-safe**: if the shipped change-set can't be determined, every `when`-suite runs (it can
    over-run, never silently skip). **Staged and untracked** new files count, since gates run before commit.
  - **Malformed config fails closed; unevaluable scope fails safe.** A bare-string array, or a suite with an
    empty/missing `command`, fails the gate (never a silent pass). An unsupported or invalid `when` pathspec
    (a brace glob like `*.{a,b}`, or bad pathspec magic) is treated as indeterminate scope, so the suite
    runs: never silently skipped.
  - **Runtime structural validation** (the schema is editor-only). The runner now rejects, fail-closed, any
    config shape that would otherwise silently disable or skip a gate: a non-object `gates` or gate, a
    non-boolean `enabled`, a `command` that is not null/string/suite-array, or a non-string-array `when`.
    `when` pathspecs are matched relative to the repo root (so a `.shipgate.json` in a subdir scopes
    correctly), not the directory `/ship` was run from.
- **`doctor`: uncovered-suite detection.** New `ship-gate.sh doctor` (which `/ship-init` runs and you can
  run any time) flags suites a single `tests.command` would silently skip: a nested package with its own
  test script, an extra/named test-runner config (e.g. `vitest.config.functions.ts`), an e2e suite, a
  `*.rules` security-rules file, and offers to wire each as a `when`-conditional suite. Advisory: it prints
  `[WARN]` lines and always exits 0; it never blocks a push.
- **CI-awareness.** `detect` now reports a `ci` field; `doctor`, `/ship-init`, and `/ship` warn when no CI is
  configured: "this gate is your only automated check before prod, keep suite coverage aggressive."
- **Deploy-connected build pre-flight.** When a deploy target is detected (Vercel / Netlify / Firebase /
  Fly.io / Render), `/ship-init` now scaffolds `gates.build.enabled: true` so a broken build is caught
  locally before it breaks the deploy. The runtime default stays `false` (existing configs are unchanged).
- **Monorepo example.** New `examples/monorepo.shipgate.json`: a self-contained multi-suite showcase (root
  app + `functions/` package + Firestore rules, per-area `when`-conditional suites, deploy-connected build).

### Changed

- A plain-string `command` behaves exactly as before: full back-compat. `ship-gate.sh detect` now reports
  a `<multi-suite: N suites>` placeholder for an array command instead of raw JSON.
- **`regression` relabeled as an advisory strategy pointer.** It was never an executable check: the runner
  never ran a command for it. Enabling it surfaces the `ai-regression-testing` strategy skill for guidance
  on test-affecting changes; it never runs a command and never blocks. For regression *suites* you want
  executed, add them to a multi-suite `gates.tests.command`. Schema + docs only; no behavior change.

### Fixed

- **Actionable error for the compound-command footgun.** If the pass-marker write and the `git push` are
  chained in a *single* command (`… write-marker … && git push …`), the push can never pass on its own
  authority: the push-block is a PreToolUse hook, so it reads the marker *before* the command runs and the
  same-command write hasn't taken effect yet: producing a baffling generic "pass is for a different commit"
  deny. The hook now detects this shape (an already-confirmed protected-branch push whose text also carries
  both the `write-marker` and `ship-gate` tokens) and, **on a marker-validation failure**, surfaces a
  specific fix: run them as two separate commands, which `/ship` already does. The message is gated on the
  failure path, so a push that *already* holds a valid pass is allowed regardless of those tokens (no
  false-deny). The new HARD RULE is documented in step 9 of the `ship` skill.

### Notes

- The multi-suite work is entirely in the deterministic runner's gate-execution path. The locked `awk`
  push-detection parser and the pass-marker are untouched; the push-block hook gained only the one additive,
  fail-closed guard above, which runs *after* the parser has already confirmed a protected-branch push.

---

## [0.3.0] - 2026-06-15

Optional default-on, and a natural-language ship trigger.

### Added

- **Say "ship it".** With the trigger rule installed, plain-language ship intent runs the
  gate: a command ("ship it", "go ahead and ship", "sync with GitHub") runs every gate and
  pushes on green; a question ("is this ready?") or a "not yet" runs the gates and reports
  without pushing. `install-local.sh` installs the rule to `~/.claude/rules/`; marketplace
  users add a one-line rule themselves (see the README).
- **On by default for a personal install.** `install-local.sh` now gates every repo, via a
  global `~/.shipgate.json` with `defaultEnabled: true`. Pass `--no-default-on` to keep it
  opt-in. A marketplace install is unchanged: still opt-in, gating only repos that contain a
  `.shipgate.json`.
- **Four ways to step out of the gate**, narrowest to broadest: one session
  (`SHIPGATE_DISABLE=1`), one repo (`/ship off`, undo with `/ship on`), the whole machine
  (`enabled: false` in `~/.shipgate.json`), or back to opt-in (`defaultEnabled: false`).
- **Per-repo on/off on the runner.** `ship-gate.sh disable | enable | status` backs `/ship
  off` and `/ship on`, and resolves correctly from a subdirectory or a linked worktree.

### Changed

- **`/ship` pushes on green when you command it.** It is now model-invocable. Run as a
  command, it writes the marker and pushes once every required gate passes and nothing needs
  your decision; run as a question, or with `--dry-run`, it reports and never pushes. This
  replaces the previous "always stop and ask" behavior. Any gate that needs your input still
  pauses.
- **The protected branch is resolved, not hardcoded.** The hook, the runner, and `/ship`
  share one resolution order (per-repo config, then global config, then `SHIPGATE_MAIN_BRANCH`,
  then `origin/HEAD`, then `main`/`master`), so they always target the same branch. Repos
  whose trunk is `master`, or anything else, work without extra config.

### Fixed

- Fail-open and edge cases found while building default-on: a non-string `mainBranch` no
  longer gates a branch that does not exist; `/ship off` disables correctly from a repo
  subdirectory and a linked worktree; and the hook and runner are held to one branch
  resolution by a 20-assertion contract test.

### Notes

- Default-on is a switch on the personal installer, not a marketplace default. The published
  plugin stays opt-in for everyone who installs it; only your own `install-local.sh` turns
  gating on everywhere, and `--no-default-on` opts out even then.

---

## [0.2.0] - 2026-05-30

Production-readiness hardening of the push-block hook.

### Changed

- **Opt-in per repo.** The push-block hook is now a no-op unless the repo contains a
  `.shipgate.json` (gated iff the file is present AND top-level `enabled != false`). A
  personal or global install no longer gates repos that never adopted ship-gate.
- **Command-position-aware push detection.** Replaced the whole-command `git push` grep with
  an O(n) `awk` shell-aware parser that honors env-assignment prefixes, git global options,
  and single / double / ANSI-C (`$'...'`) quoting plus backslash-newline continuation. Removed
  the `if:"Bash(git push *)"` matcher so `check-push.sh` is the single gate.

### Fixed

- Seven fail-open classes in push detection, found by a 14-lens deep review + 3 adversarial
  red-teams: O(n²) timeout-padding, env-assignment prefix, double-quote & `$'...'`
  escaped-quote parity, backslash-newline continuation, control-byte record split, the
  `if`-matcher under-match, and space-form value-globals / tab-refspec / subshell.
- `awk` is now a dependency (POSIX-ubiquitous; the hook fails **closed** if it is missing).

### Notes

- Scope boundary (documented, by design): a guardrail against accidental and normal un-gated
  pushes, **not** a sandbox: git invoked via a wrapper (`bash -c`, `eval`, `sudo`, …) or
  obscured by I/O redirection is out of scope.

---

## [0.1.0] - 2026-05-29

Initial release.

### Added

- **Deterministic runner** (`scripts/ship-gate.sh`) with `detect`, `run`, and
  `write-marker` subcommands. Auto-detects test, lint, typecheck, build, and deploy
  commands from project files (`package.json`, `Cargo.toml`, `pyproject.toml`,
  `go.mod`, etc.). Runs gates in sequence; exits non-zero on first failure.
  Never silently passes a gate with no command: surfaces `[WARN] <gate>: no command
  detected` and requires user acknowledgment.

- **Secret-scan gate** (`scripts/secret-scan.sh`). Scans diff added lines for
  credential patterns; non-zero exit blocks the ship.

- **Push-block PreToolUse hook** (`hooks/hooks.json` + `scripts/check-push.sh`).
  Intercepts `git push` to the main branch before the tool executes.
  Denies the push unless a valid gate-pass marker exists for the exact HEAD commit,
  on the correct branch, within the configured TTL. Because this is a PreToolUse
  hook, `--no-verify` cannot bypass it. Reads `.shipgate.json` directly for
  `mainBranch` and `markerTtlSeconds`; falls back to env vars and built-in defaults.

- **`/ship` orchestrator** (`skills/ship/SKILL.md`). Manual-only gate runner:
  - Parses `--hotfix`, `--dry-run`, `--audit`, `--deep` flags.
  - Classifies changed files into buckets (docs, ui, logic, security-sensitive,
    config/infra, test-affecting) using project `scoping` globs.
  - Docs-only pushes skip all judgment gates.
  - Runs deterministic gates via the bundled runner.
  - Runs judgment gates (codeReview, security, uat, regression) via 3-tier
    resolution: upgrade skill -> bundled default -> manual fallback.
  - Supports heavy gates (`--audit` / `--deep`) with fallback to bundled checklists
    when `/deep-review` is unavailable.
  - Suggests `--audit` / `--deep` automatically when configurable thresholds fire
    (files changed, areas changed, diff lines, risky paths, release context).
  - Prints a Gate Status Summary with ASCII-only status tags before asking for
    confirmation.
  - Writes the pass-marker only after explicit user confirmation ("yes"), then
    pushes/merges to main. Includes merge guard for feature branches.
  - `--hotfix` fast path skips uat/regression/audit/deep; keeps tests, codeReview,
    secretScan, security; appends a `DECISIONS.md` entry.
  - `--dry-run` stops after the summary without writing a marker or pushing.

- **Scenario matrix** (`skills/ship/references/scenario-matrix.md`). Documents
  which gates run under which change-type conditions and the default suggestion
  thresholds for heavy gates.

- **`/ship-init`** (`skills/ship-init/SKILL.md`). One-shot setup helper. Runs
  `ship-gate.sh detect`, writes a populated `.shipgate.json` scaffold, and
  explains the config knobs. No-overwrite guard: asks before replacing an
  existing file.

- **`/ship-review`** (`skills/ship-review/SKILL.md`). Bundled code-review
  judgment gate. Invokes `/code-review` on the diff, applies the distilled
  `code-review-checklist.md`, emits Approve/Warning/Block. Falls back to the
  `ship-reviewer` agent when `/code-review` is unavailable.

- **`/ship-security`** (`skills/ship-security/SKILL.md`). Bundled security
  judgment gate. Applies `security-checklist.md` to changed files; goes deeper
  on files matching `scoping.security` globs. Optionally augments with
  `/security-review` when available.

- **`ship-reviewer` agent** (`agents/ship-reviewer.md`). Self-contained fallback
  code-reviewer. Embeds five review dimensions (correctness, security, immutability,
  performance, maintainability) inline; no external skill required at runtime.
  Also usable directly via `codeReview.upgrade: "ship-reviewer"`.

- **Bundled reference checklists** (each under its skill's `references/` dir):
  - `code-review-checklist.md` - distilled from vibe-security, code-reviewer, OWASP
  - `security-checklist.md` - distilled from vibe-security, OWASP, gitleaks
  - `audit-checklist.md` - whole-codebase systemic sweep
  - `deep-review-lenses.md` - iterative 14-lens methodology

- **`.shipgate.json` configuration** with JSON Schema (Draft-07,
  `schema/shipgate.schema.json`). Per-project config covers: `mainBranch`,
  `gates` (tests/lint/typecheck/build/secretScan/codeReview/security/uat),
  `heavyGates` (audit/deep with `suggestWhen` thresholds), `regression`,
  `scoping` globs, `deploy` auto-detection, `hotfix.skipGates`,
  `markerTtlSeconds`. Runtime deep-merges over built-in defaults; any subset
  of keys is valid.

- **Example config** (`examples/example.shipgate.json`). Real-world
  project config showing all sections.

- **Mode A installer** (`install-local.sh`). Copies skills and agent into
  `~/.claude/`, rewrites `${CLAUDE_PLUGIN_ROOT}` to an absolute path, strips the
  `ship-gate:` namespace, backs up any existing `~/.claude/skills/ship.md`, and
  merges the push-block hook into `~/.claude/settings.json` idempotently.
  Accepts `--yes` for non-interactive use.

- **Mode B marketplace install** via `/plugin marketplace add` +
  `/plugin install ship-gate@ship-gate`. Commands namespaced as
  `/ship-gate:ship`, `/ship-gate:ship-init`, etc. Hooks auto-activate.

- **Test suite** (`scripts/test/`). Covers the bash runner, marker logic,
  push-block hook (including spaced-path variants), secret-scan, config
  resolution, detection, and the Mode A installer. All tests pass at `FAIL=0`.
