#!/usr/bin/env bash
# v0.5.11 (wish-list N2): write-marker requires a receipt from each enabled judgment gate (codeReview, security).
# Measured 2026-12-04: /shipgate called its code-review helper in 2 of 7 headless runs and its security helper in 0 of 7
# (docs/reviews/2026-12-04-n2-and-regression). The helpers now record a receipt; write-marker refuses without one.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; SG="$DIR/../ship-gate.sh"
GCFG_TEST="$(mktemp -u)"; export SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST"
ROOT=$(mktemp -d); N=0
mk(){ N=$((N+1)); W="$ROOT/r$N/work"; UP="$ROOT/r$N/up.git"; mkdir -p "$W"
  git init -q -b main "$W"; git init -q --bare "$UP"; git -C "$W" config user.email t@t; git -C "$W" config user.name t
  printf '{"mainBranch":"main"}\n' > "$W/.shipgate.json"; echo base > "$W/base.txt"
  git -C "$W" add -A; git -C "$W" commit -q -m base; git -C "$W" remote add origin "$UP"; git -C "$W" push -q origin main; }
code(){ printf '%s\n' "$2" > "$W/$1"; git -C "$W" add -A; git -C "$W" commit -q -m "change $1"; }
wm(){ RC=0; OUT=$(bash "$SG" write-marker "$W" false 2>&1) || RC=$?; }
rr(){ RC2=0; OUT2=$(cd "$W" && bash "$SG" review-receipt . "$1" "$2" 2>&1) || RC2=$?; }
marker(){ [ -f "$W/.git/shipgate/last-pass.json" ] && echo present || echo absent; }

mk; code app.js 'console.log(1)'; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R1: code change, no receipts => write-marker refuses"
assert_eq "$(marker)" "absent" "R1b: no marker written"
assert_contains "$OUT" "ship-review" "R1c: the message names the code-review helper"
assert_contains "$OUT" "Next step:" "R1d: the message gives a next step"
rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R2: both receipts for this change => write-marker writes"
assert_eq "$(marker)" "present" "R2b: marker written"
mk; code app.js 'x'; rr codeReview Approve; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R3: only the code-review receipt => refuses"
assert_contains "$OUT" "ship-security" "R3b: the message names the security helper"
mk; code app.js 'x'; rr codeReview Approve; rr security Warning; code app.js 'y'; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R4: code changed after the review => refuses"
assert_contains "$OUT" "app.js" "R4b: the message names what changed since the review"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; code NOTES.md 'more docs'; wm
assert_eq "$RC" "0" "R5: only .md files changed after the review => writes"
mk; code README.md 'docs only'; wm
assert_eq "$RC" "0" "R6: a docs-only change needs no receipts => writes"
mk; printf '{"mainBranch":"main","gates":{"codeReview":{"enabled":false}}}\n' > "$W/.shipgate.json"; code app.js 'x'; rr security Approve; wm
assert_eq "$RC" "0" "R7: codeReview disabled in config => only security is needed"
mk; code app.js 'x'; rr codeReview Block
assert_eq "$([ "$RC2" -ne 0 ] && echo refused || echo recorded)" "refused" "R8: a Block verdict is not recorded"
assert_eq "$([ -f "$W/.git/shipgate/receipt-codeReview.json" ] && echo yes || echo no)" "no" "R8b: no receipt file after a Block"
rr nonsense Approve
assert_eq "$([ "$RC2" -ne 0 ] && echo refused || echo recorded)" "refused" "R9: an unknown gate is refused"
rr security Maybe
assert_eq "$([ "$RC2" -ne 0 ] && echo refused || echo recorded)" "refused" "R9b: an unknown verdict is refused"
mk; code app.js 'x'; mkdir -p "$W/.git/shipgate"; : > "$W/.git/shipgate/disabled"; wm
assert_eq "$RC" "0" "R10: /shipgate off => no receipts needed (the hook needs no marker then)"
mk; printf 'dirty\n' > "$W/app.js"; rr codeReview Approve; rr security Approve; git -C "$W" add -A; git -C "$W" commit -q -m later; wm
assert_eq "$RC" "0" "R11: reviewed before committing, then committed unchanged => writes"
mk; git -C "$W" checkout -q -b feature; code app.js 'feat'; rr codeReview Approve; rr security Approve
git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$RC" "0" "R12: reviewed on a feature branch, merged into main => writes"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; printf '{not json' > "$W/.git/shipgate/receipt-security.json"; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R13: a corrupt receipt => refuses"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve
jq '.ts = 1000' "$W/.git/shipgate/receipt-security.json" > "$W/t.json" && mv "$W/t.json" "$W/.git/shipgate/receipt-security.json"; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R14: a receipt older than a day => refuses"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve
jq '.verdict = "Block"' "$W/.git/shipgate/receipt-security.json" > "$W/t.json" && mv "$W/t.json" "$W/.git/shipgate/receipt-security.json"; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R15: a receipt edited to Block => refuses"
mk; printf '{"mainBranch":"main","gates":{"codeReview":{"enabled":false},"security":{"enabled":false}}}\n' > "$W/.shipgate.json"; code app.js 'x'; wm
assert_eq "$RC" "0" "R16: both judgment gates disabled => writes"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; git -C "$W" checkout -q -b side; code other.js 'z'; git -C "$W" checkout -q main; wm
assert_eq "$RC" "0" "R17: a commit on another branch does not touch the shipped tip => writes"
mk; code app.js 'x'; printf 'scratch\n' > "$W/leftover.js"; rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R18: an uncommitted leftover the push does not send does not spoil the receipt => writes"
mk; git -C "$W" checkout -q -b release; printf '{"mainBranch":"release"}\n' > "$W/.shipgate.json"; code app.js 'x'; rr codeReview Approve; rr security Approve; code app.js 'y'; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R19: a branch origin has never seen, code changed after the review => refuses"
mk; git -C "$W" remote remove origin; code app.js 'x'; rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R20: no origin remote at all, reviewed => writes"
mk; code app.js 'x'; mkdir -p "$W/sub"; RC2=0; ( cd "$W/sub" && bash "$SG" review-receipt . codeReview Approve && bash "$SG" review-receipt . security Approve ) >/dev/null 2>&1 || RC2=$?; wm
assert_eq "$RC2:$RC" "0:0" "R21: receipts recorded from a subdirectory count for the repo"
mk; git -C "$W" checkout -q -b feature; code app.js 'a'; rr codeReview Approve; rr security Approve; code app.js 'b'
git -C "$W" push -q origin feature; git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R22: feature branch backed up to origin, code changed after the review, merged => refuses"
assert_contains "$OUT" "app.js" "R22b: the message names the file changed since the review"
mk; printf 'const a = 1;\nconst b = 2;\nconst c = 3;\n' > "$W/app.js"; git -C "$W" add -A; git -C "$W" commit -q -m app; git -C "$W" push -q origin main
rr codeReview Approve; rr security Approve; git -C "$W" mv app.js notes.md; git -C "$W" commit -q -m rename; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R23: a code file renamed to .md after the review => refuses"
mk; printf '{"mainBranch":"main","gates":{"codeReview":{"enabled":"false"},"security":{"enabled":"false"}}}\n' > "$W/.shipgate.json"; code app.js 'x'; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R24: enabled written as the string \"false\" does not turn a gate off"
mk; git -C "$W" commit -q --allow-empty -m 'trigger CI'; wm
assert_eq "$RC" "0" "R25: an empty commit (nothing new to send) needs no receipts => writes"
mk; code app.js 'v1'; git -C "$W" push -q origin main; rr codeReview Approve; rr security Approve
code app.js 'v2'; git -C "$W" update-ref refs/remotes/origin/main HEAD; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R26: the local origin/main is ahead of what origin really has (stale) => the fresh read still refuses"
U="$ROOT/unborn"; git init -q -b main "$U"; printf 'x\n' > "$U/app.js"; RC2=0; ( cd "$U" && bash "$SG" review-receipt . codeReview Approve ) >/dev/null 2>&1 || RC2=$?
assert_eq "$RC2" "0" "R27: a receipt can be recorded in a repo with no commit yet"
mk; code app.js 'v1'; rr codeReview Approve; rr security Approve; code app.js 'v2'; git -C "$W" push -q origin main
git init -q --bare "$ROOT/r$N/other.git"; git -C "$W" config remote.origin.pushurl "$ROOT/r$N/other.git"; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R28: origin pushes to another url (pushurl), what it fetches proves nothing => refuses a stale review"
mk; printf '{"mainBranch":"main","gates":{"secretScan":{"enabled":false}}}\n' > "$W/.shipgate.json"; code app.js 'v1'; rr codeReview Approve; rr security Approve; code app.js 'v2'
git -C "$W" update-ref refs/shipgate/scan/origin/main HEAD; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R29: secret scan disabled, so no fresh read of origin: an old scan ref is not trusted => refuses"
mk; code app.js 'main-only'; git -C "$W" checkout -q -b feature; code feature.js 'feat'; rr codeReview Approve; rr security Approve
git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R30: a commit on local main (not on origin) was outside the feature review => refuses"
assert_contains "$OUT" "did not cover" "R30b: the message says the review did not cover it"
rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R30c: the helpers run again from main (the recovery the message gives) => writes"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; rr codeReview Block; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R31: a later Block clears the earlier approval => refuses"
assert_eq "$([ -f "$W/.git/shipgate/receipt-codeReview.json" ] && echo yes || echo no)" "no" "R31b: the Block removed the old receipt"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; code app.js 'y'
RC=0; ( comm(){ return 2; }; export -f comm; bash "$SG" write-marker "$W" false ) >/dev/null 2>&1 || RC=$?
assert_eq "$RC" "4" "R32: comm fails while checking a stale review => refuses (exit 4), not an empty match"
mk; code app.js 'x'; rr codeReview Approve; rr security Approve; TIPSHA=$(git -C "$W" rev-parse main)
RC=0; ( export TIPSHA; git(){ case "$*" in *"--name-only refs/shipgate/scan/origin/main $TIPSHA") return 2;; esac; command git "$@"; }; export -f git; bash "$SG" write-marker "$W" false ) >/dev/null 2>&1 || RC=$?
assert_eq "$RC" "4" "R32b: the read of what the push sends fails => refuses (exit 4)"
mk; code app.js 'x'; git -C "$W" push -q origin main; rr codeReview Approve; rr security Approve; git -C "$W" rm -q app.js; git -C "$W" commit -q -m 'remove app'
git -C "$W" config remote.origin.pushurl "file://$UP"; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R33: origin's copy unknown (pushurl differs), a code file deleted after the review => refuses"
mk; mkdir "$W/dep"; git -C "$W/dep" init -q; git -C "$W/dep" -c user.email=t@t -c user.name=t commit -q --allow-empty -m d1
git -C "$W" add dep 2>/dev/null; git -C "$W" commit -q -m 'add dep'; git -C "$W" push -q origin main; rr codeReview Approve; rr security Approve
git -C "$W/dep" -c user.email=t@t -c user.name=t commit -q --allow-empty -m d2; git -C "$W" add dep; git -C "$W" commit -q -m 'bump dep'
git -C "$W" config diff.ignoreSubmodules all; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R34: a submodule update after the review is not hidden by diff.ignoreSubmodules=all => refuses"
mk; printf 'reviewed\n' > "$W/app.js"; git -C "$W" add app.js; printf 'follow-up kept locally\n' >> "$W/app.js"; rr codeReview Approve; rr security Approve
git -C "$W" commit -q -m 'ship staged patch'; wm
assert_eq "$RC" "0" "R35: a reviewed partial commit (follow-up edits left unstaged) => writes"
mk; printf '{"mainBranch":"main","gates":{"secretScan":{"enabled":false}}}\n' > "$W/.shipgate.json"; git -C "$W" commit -qam cfg; git -C "$W" push -q origin main
code app.js 'main-only'; git -C "$W" checkout -q -b feature; code feature.js 'feat'; rr codeReview Approve; rr security Approve
git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R36: secret scan off (no fresh origin copy), local-main commit outside the feature review => refuses"
rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R36b: the helpers run again from main => writes (no stuck state)"
mk; git init -q --bare "$ROOT/r$N/empty.git"; git -C "$W" remote set-url origin "$ROOT/r$N/empty.git"; git -C "$W" update-ref -d refs/remotes/origin/main
code app.js 'main-only'; git -C "$W" checkout -q -b feature; code feature.js 'feat'; rr codeReview Approve; rr security Approve
git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$([ "$RC" -ne 0 ] && echo refused || echo written)" "refused" "R37: origin lacks the branch (first push), the feature review did not cover local main => refuses"
rr codeReview Approve; rr security Approve; wm
assert_eq "$RC" "0" "R37b: the helpers run again from main (whole history is the diff) => writes"
assert_summary
