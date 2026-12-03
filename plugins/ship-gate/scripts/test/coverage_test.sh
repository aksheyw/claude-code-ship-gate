#!/usr/bin/env bash
# File-coverage manifest (2026-07-23). THE GAP: the codeReview gate is a JUDGMENT gate — an LLM reads the
# diff and returns a verdict. On a large changeset (the real case: 20 commits, 44 files) a model quietly
# reviews a subset and still reports "looks good", and nothing in ship-gate ever asserted otherwise. The
# deterministic tier had no say in WHICH files got looked at.
#
# THE FIX, in this project's own idiom (deterministic engineering decides what must not be got wrong; the
# agent judges): `ship-gate.sh changed-files` emits the authoritative list of files in the shipped change,
# computed in bash from git — not from the model's reading of the diff. /shipgate then requires the reviewer to
# account for every path on that list before the gate can go green (SKILL.md step 4).
#
# Deliberately NOT a new deterministic gate: it produces a manifest, never a pass/fail. The runner keeps
# exit-code semantics for gates that actually EXECUTE something.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; . "$DIR/../lib/config.sh"
SG="$DIR/../ship-gate.sh"

mk(){ local d; d=$(mktemp -d); git -C "$d" init -q
  git -C "$d" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$d" branch -M main
  printf '%s\n' "$d"; }
commit_on(){ git -C "$1" add -A >/dev/null 2>&1; git -C "$1" -c user.email=t@t -c user.name=t commit -qm "$2"; }

# --- committed changes on a feature branch are listed (the shipped range vs the protected branch) -------
A=$(mk); git -C "$A" checkout -qb feature
mkdir -p "$A/src"; : > "$A/src/one.js"; : > "$A/src/two.js"; commit_on "$A" work
outA=$(bash "$SG" changed-files "$A")
assert_contains "$outA" "src/one.js" "changed-files: committed file on a feature branch is listed"
assert_contains "$outA" "src/two.js" "changed-files: every committed file is listed, not just the first"

# --- staged, unstaged and untracked all count: /shipgate runs the gates BEFORE committing, so a file that is
# --- only staged (or not yet added) is still part of what is about to ship and must be reviewed ---------
B=$(mk); git -C "$B" checkout -qb feature
: > "$B/tracked.js"; commit_on "$B" base
printf 'x\n' > "$B/tracked.js"                                   # unstaged modification
: > "$B/staged.js"; git -C "$B" add staged.js                     # staged addition
: > "$B/untracked.js"                                             # untracked new file
outB=$(bash "$SG" changed-files "$B")
assert_contains "$outB" "tracked.js" "changed-files: unstaged modification counted"
assert_contains "$outB" "staged.js" "changed-files: staged addition counted"
assert_contains "$outB" "untracked.js" "changed-files: untracked new file counted (it ships too)"

# --- git-ignored files must NOT appear (they are not part of the change under review) -------------------
C=$(mk); git -C "$C" checkout -qb feature
printf 'secrets/\n' > "$C/.gitignore"; commit_on "$C" ignore
mkdir -p "$C/secrets"; : > "$C/secrets/key.txt"; : > "$C/real.js"
outC=$(bash "$SG" changed-files "$C")
assert_contains "$outC" "real.js" "changed-files: a real new file is listed"
case "$outC" in *secrets/key.txt*) assert_eq "listed-ignored" "excluded" "changed-files: git-ignored files must not be listed";; *) : ;; esac

# --- no duplicates: a file that is both committed in the range AND modified again must appear once ------
D=$(mk); git -C "$D" checkout -qb feature
: > "$D/dup.js"; commit_on "$D" add
printf 'more\n' > "$D/dup.js"                                     # now also unstaged
n=$(bash "$SG" changed-files "$D" | grep -c '^dup\.js$')
assert_eq "$n" "1" "changed-files: a path appears exactly once even when committed AND modified"

# --- a clean repo sitting on the protected branch with nothing pending yields an empty list, exit 0 -----
E=$(mk)
erc=0; oute=$(bash "$SG" changed-files "$E") || erc=$?
assert_eq "$erc" "0" "changed-files: clean repo exits 0"
assert_eq "$oute" "" "changed-files: clean repo lists nothing"

# --- outside a git repo: empty and exit 0, never a crash under set -e -----------------------------------
NR=$(mktemp -d)
nrc=0; outnr=$(bash "$SG" changed-files "$NR") || nrc=$?
assert_eq "$nrc" "0" "changed-files: non-git directory exits 0 (no set -e abort)"
assert_eq "$outnr" "" "changed-files: non-git directory lists nothing"

# --- paths with spaces and non-ASCII survive intact. git QUOTES non-ASCII paths by default, which would
# --- hand the reviewer a mangled path it cannot match against the diff; core.quotePath=false prevents it.
F=$(mk); git -C "$F" checkout -qb feature
mkdir -p "$F/a dir"; : > "$F/a dir/my file.js"; : > "$F/café_señor.js"
outF=$(bash "$SG" changed-files "$F")
assert_contains "$outF" "a dir/my file.js" "changed-files: a path containing spaces is listed intact"
assert_contains "$outF" "café_señor.js" "changed-files: a non-ASCII path is byte-exact, not octal-escaped"
case "$outF" in *'\3'*) assert_eq "escaped" "byte-exact" "changed-files: no git octal escaping in the manifest";; *) : ;; esac

# --- the manifest is one path per line, so a consumer can count it and diff it against what was reviewed
G=$(mk); git -C "$G" checkout -qb feature
mkdir -p "$G/p"; for i in 1 2 3 4 5; do : > "$G/p/f$i.js"; done; commit_on "$G" many
lines=$(bash "$SG" changed-files "$G" | wc -l | tr -d ' ')
assert_eq "$lines" "5" "changed-files: emits exactly one path per line (countable coverage denominator)"

# --- it is a MANIFEST, not a gate: it never fails the ship on its own, whatever the change looks like ---
H=$(mk); git -C "$H" checkout -qb feature
: > "$H/x.js"; commit_on "$H" x
hrc=0; bash "$SG" changed-files "$H" >/dev/null || hrc=$?
assert_eq "$hrc" "0" "changed-files: always exits 0 — it reports scope, it does not gate"

# --- ON THE PROTECTED BRANCH ITSELF, committed-but-unpushed work MUST be listed (2026-08-15, a production project
# --- S173: /shipgate ran from `main` with 6 unpushed commits and the manifest returned 4 files for a push
# --- that carried 45, sixteen of them on the money path. `merge-base main HEAD` == HEAD when you ARE on
# --- main, so the committed range collapsed to empty and only the dirty worktree was left. The push
# --- target — the protected branch's REMOTE ref — is the right base there. The gate reported 4/4 files
# --- and was, by its own definition, complete. --------------------------------------------------------
mk_with_remote(){ local d r; d=$(mk); r=$(mktemp -d)
  git -C "$r" init -q --bare
  git -C "$d" remote add origin "$r"
  git -C "$d" push -q origin main 2>/dev/null
  git -C "$d" branch --set-upstream-to=origin/main main >/dev/null 2>&1 || true
  printf '%s\n' "$d"; }

# --- SIX unpushed commits, not one. A one-commit fixture cannot tell the push target apart from
# --- `HEAD~1`, and a red-team pass (2026-08-16) made three deliberately wrong implementations —
# --- base=HEAD~1, a hardcoded origin/main, base=root-commit — score a full green on the one-commit
# --- version of this test. S173's real shape was SIX commits, so that is what the fixture uses. -------
P=$(mk_with_remote)
mkdir -p "$P/src"
: > "$P/src/already-shipped.js"; commit_on "$P" "shipped earlier"
git -C "$P" push -q origin main; git -C "$P" fetch -q origin
for i in 1 2 3 4 5 6; do : > "$P/src/money$i.js"; commit_on "$P" "unpushed commit $i"; done
outP=$(bash "$SG" changed-files "$P")
for i in 1 2 3 4 5 6; do
  assert_contains "$outP" "src/money$i.js" "changed-files: unpushed commit $i of 6 on the PROTECTED branch is listed"
done
# over-reporting is a failure too: a manifest listing the whole history is unreviewable, and it trains
# the reviewer to ignore the list. History already on the protected remote ref must NOT reappear.
case "$outP" in *already-shipped.js*) assert_eq "listed-history" "excluded" "changed-files: already-pushed history is not re-listed on the protected branch";; *) : ;; esac

# --- and the unpushed range composes with the dirty worktree rather than replacing it -------------------
Q=$(mk_with_remote)
: > "$Q/committed.js"; commit_on "$Q" "unpushed commit"
: > "$Q/untracked.js"
outQ=$(bash "$SG" changed-files "$Q")
assert_contains "$outQ" "committed.js" "changed-files: unpushed commit counted alongside the worktree"
assert_contains "$outQ" "untracked.js" "changed-files: worktree still counted when an unpushed range exists"

# --- on the protected branch with NOTHING unpushed, a clean repo still lists nothing (no phantom range) -
R=$(mk_with_remote)
rrc=0; outR=$(bash "$SG" changed-files "$R") || rrc=$?
assert_eq "$rrc" "0" "changed-files: protected branch in sync with its remote exits 0"
assert_eq "$outR" "" "changed-files: protected branch in sync with its remote lists nothing"

# --- a repo on the protected branch with NO remote at all must not crash and must still list the worktree
S=$(mk)
: > "$S/local-only.js"
src=0; outS=$(bash "$SG" changed-files "$S") || src=$?
assert_eq "$src" "0" "changed-files: no-remote repo on the protected branch exits 0"
assert_contains "$outS" "local-only.js" "changed-files: no-remote repo still lists its worktree"

# --- the upstream may track a branch that ALREADY CONTAINS HEAD while the protected remote ref does
# --- not. Anchoring on `@{upstream}` collapses the manifest to empty there and hides committed
# --- money-path files — the S173 failure reached through the new code path (red team F2). The base
# --- must come from what is on NO remote ref, never from one guessed ref. ----------------------------
U=$(mk_with_remote)
: > "$U/api-payment.js"; commit_on "$U" "payment work"
: > "$U/api-webhook.js"; commit_on "$U" "webhook work"
git -C "$U" push -q origin main:refs/heads/pr-1            # the work IS on the remote, under another name
git -C "$U" fetch -q origin
git -C "$U" branch --set-upstream-to=origin/pr-1 main >/dev/null 2>&1 || true
outU=$(bash "$SG" changed-files "$U")
assert_contains "$outU" "api-payment.js" "changed-files: upstream tracking another branch does not hide committed files"
assert_contains "$outU" "api-webhook.js" "changed-files: every file stays visible when upstream != protected ref"

# --- FIRST ship of a new repo: the remote exists, the protected ref has never been pushed. There is no
# --- ref to diff against, so the whole history is what ships and every tracked file must be listed
# --- (red team F3). Under-reporting here is the same silent false all-clear. ------------------------
V=$(mk); R=$(mktemp -d); git -C "$R" init -q --bare; git -C "$V" remote add origin "$R"
mkdir -p "$V/api"; : > "$V/api/payment.js"; : > "$V/api/webhook.js"; commit_on "$V" "first ship"
outV=$(bash "$SG" changed-files "$V")
assert_contains "$outV" "api/payment.js" "changed-files: first push to a never-pushed protected ref lists its files"
assert_contains "$outV" "api/webhook.js" "changed-files: first push lists every tracked file, not just the worktree"

# --- the remote need not be called origin. Hardcoding `origin/<protected>` hides everything here. ----
W=$(mk); RW=$(mktemp -d); git -C "$RW" init -q --bare; git -C "$W" remote add upstream "$RW"
: > "$W/base.js"; commit_on "$W" base
git -C "$W" push -q upstream main; git -C "$W" fetch -q upstream
: > "$W/after-push.js"; commit_on "$W" "unpushed"
outW=$(bash "$SG" changed-files "$W")
assert_contains "$outW" "after-push.js" "changed-files: a remote not named origin still anchors the manifest"
case "$outW" in *base.js*) assert_eq "listed-pushed" "excluded" "changed-files: already-pushed file must not be re-listed";; *) : ;; esac

assert_summary
