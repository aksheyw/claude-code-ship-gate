#!/usr/bin/env bash
# v0.5.7: the secret scan must see every commit a push would send, fail closed on a git error, and
# write-marker must refuse to bless a push whose commits carry a key. Spec: docs/reviews/2026-10-24-v057-secret-scan/BUILD-SPEC.md §4.
# Threat model: a solo developer's own pushes. The bug class is fail-open (a key reaches a remote unscanned).
# Fixtures: a repo plus a bare "remote" advanced by FETCHING into it. This file never runs `git push`.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"
SCAN="$DIR/../secret-scan.sh"; SG="$DIR/../ship-gate.sh"
export SHIPGATE_GLOBAL_CONFIG=/nonexistent/shipgate.json; unset SHIPGATE_MAIN_BRANCH || true
[ "$(id -u)" != 0 ] || { echo "do not run as root (T9 relies on chmod 000)"; exit 2; }
ROOT=$(mktemp -d); ROOT=$(cd "$ROOT" && pwd -P)
cleanup(){ chmod -R u+rwX "$ROOT" 2>/dev/null || true; rm -rf "$ROOT"; }
trap cleanup EXIT
KEY="sk-or-v1-$(printf 'a%.0s' {1..40})"
N=0
# mk <branch> [remote-name] [mode]  -> sets W (work repo) and UP (bare remote).
#   mode "pushed" (default): remote carries <branch> at the base commit.
#   mode "nobranch": remote exists but holds only a differently named branch (first push).
#   mode "noremote": no remote at all.
mk(){ local br="$1" rn="${2:-origin}" mode="${3:-pushed}" base
  N=$((N+1)); base="$ROOT/r$N"; mkdir -p "$base"
  W="$base/work"; UP="$base/up.git"
  git init -q -b "$br" "$W"; git init -q --bare "$UP"
  git -C "$W" config user.email t@t; git -C "$W" config user.name t
  echo base > "$W/base.txt"; git -C "$W" add base.txt; git -C "$W" commit -q -m base
  [ "$mode" = noremote ] && return 0
  if [ "$mode" = nobranch ]; then git -C "$UP" fetch -q "$W" "$br:dev"; else git -C "$UP" fetch -q "$W" "$br:$br"; fi
  git -C "$W" remote add "$rn" "$UP"; git -C "$W" fetch -q "$rn"; }
commit_file(){ printf '%s\n' "$2" > "$W/$1"; git -C "$W" add "$1"; git -C "$W" commit -q -m "add $1"; }
# scan [args...] -> RC and OUT from the scanner run inside $W. Exit code captured as a statement.
scan(){ RC=0; OUT=$( cd "$W" && bash "$SCAN" "$@" 2>&1 ) || RC=$?; }
marker(){ echo "$W/.git/shipgate/last-pass.json"; }
rcpt(){ ( cd "$1" && bash "$SG" review-receipt . codeReview Approve && bash "$SG" review-receipt . security Approve ) >/dev/null 2>&1 || true; }   # v0.5.11: write-marker needs review receipts (receipt_test.sh)
wm(){ rcpt "$W"; RC=0; OUT=$( bash "$SG" write-marker "$W" 2>&1 ) || RC=$?; }

# T1: key committed, unpushed, on the protected branch (bug: only the worktree diff was scanned).
mk main; commit_file k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "T1: unpushed committed key on main => rc 1"

# T2: key added then deleted in a later commit, both unpushed (the key still ships in history).
mk main; commit_file k.txt "k=\"$KEY\""; git -C "$W" rm -q k.txt; git -C "$W" commit -q -m rm; scan
assert_eq "$RC" "1" "T2: key added then deleted, both unpushed => rc 1"

# T3: key in a feature-branch commit.
mk main; git -C "$W" checkout -q -b feat; commit_file k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "T3: key in a feature-branch commit => rc 1"

# T4 (F1): key committed unpushed on local main, then branch off and scan from the branch.
mk main; commit_file k.txt "k=\"$KEY\""; git -C "$W" checkout -q -b feat; commit_file ok.txt "fine"; scan
assert_eq "$RC" "1" "T4: F1 key on unpushed local main, scan from branch => rc 1"

# T4b: the key commit sits on local main, which HEAD (a branch cut BEFORE it) does not contain. Only the
# refs/heads/main tip in the range reaches it.
mk main; git -C "$W" checkout -q -b feat; git -C "$W" checkout -q main; commit_file k.txt "k=\"$KEY\""
git -C "$W" checkout -q feat; commit_file ok.txt "fine"; scan
assert_eq "$RC" "1" "T4b: key on local main not reachable from HEAD (branch cut earlier) => rc 1"

# T5: first push. The remote exists but has no main; the key sits in an early commit.
mk main origin nobranch; commit_file k.txt "k=\"$KEY\""; commit_file ok.txt "fine"; scan
assert_eq "$RC" "1" "T5: first push (remote has no main), key in early commit => rc 1"

# T6 (F3 control): repo on master, no mainBranch config. P resolves to main, which the remote lacks.
# A key already sits on the remote's master; one clean new commit. Pushed history must not be re-scanned.
mk master
printf 'k="%s"\n' "$KEY" > "$W/old.txt"; git -C "$W" add old.txt; git -C "$W" commit -q -m old
git -C "$UP" fetch -q "$W" master:master; git -C "$W" fetch -q origin
commit_file ok.txt "clean"; scan
assert_eq "$RC" "0" "T6: F3 control, key already on remote master, clean new commit => rc 0"

# T7: the remote is not named origin.
mk main upstream; commit_file k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "T7: remote named upstream, unpushed key => rc 1"

# T8 (B): key on line 1 of a 200,000-line staged diff. grep -q closing the pipe early must not hide it.
mk main; { echo "k=\"$KEY\""; seq 1 200000 | sed 's/^/line /'; } > "$W/big.txt"; git -C "$W" add big.txt; scan
assert_eq "$RC" "1" "T8: CS key on line 1 of a 200k-line staged diff => rc 1"
mk main; { echo "password = \"$(printf 'Z%.0s' {1..24})\""; seq 1 200000 | sed 's/^/line /'; } > "$W/big.txt"; git -C "$W" add big.txt; scan
assert_eq "$RC" "1" "T8: CI password pattern on line 1 of a 200k-line staged diff => rc 1"

# T9 (F2): a git failure while reading the range must fail closed (rc 2), not read as clean.
mk main; commit_file k.txt "clean"
H=$(git -C "$W" rev-parse HEAD); OBJ="$W/.git/objects/${H:0:2}/${H:2}"
[ -f "$OBJ" ] || { echo "T9 fixture error: loose object missing"; exit 2; }
chmod 000 "$OBJ"; scan; chmod 644 "$OBJ"
assert_eq "$RC" "2" "T9: F2 unreadable HEAD commit object => rc 2"
assert_contains "$OUT" "could not read" "T9: stderr names the cause (could not read)"
chmod 000 "$OBJ"; scan --marker; chmod 644 "$OBJ"
assert_eq "$RC" "2" "T9b: --marker with unreadable HEAD commit object => rc 2"
assert_contains "$OUT" "could not read" "T9b: stderr names the cause (could not read)"

# T10: an untracked text file holding a key.
mk main; printf 'k="%s"\n' "$KEY" > "$W/new.txt"; scan
assert_eq "$RC" "1" "T10: untracked text file with a key => rc 1"

# T11: a key is committed on main AFTER the gates would have passed; write-marker must refuse.
mk main; commit_file k.txt "k=\"$KEY\""; wm
assert_eq "$RC" "1" "T11: write-marker with a committed key exits 1"
assert_contains "$OUT" "secret found in the commits this push would send" "T11: stderr names the cause"
assert_eq "$([ -f "$(marker)" ] && echo present || echo absent)" "absent" "T11: no marker file written"

# T12: a feature branch carrying a key merged into main with --no-ff.
mk main; git -C "$W" checkout -q -b feat; commit_file k.txt "k=\"$KEY\""; git -C "$W" checkout -q main
git -C "$W" merge -q --no-ff -m merge feat; wm
assert_eq "$RC" "1" "T12: write-marker after --no-ff merge of a key branch exits 1"
assert_contains "$OUT" "secret found in the commits this push would send" "T12: stderr names the cause"
assert_eq "$([ -f "$(marker)" ] && echo present || echo absent)" "absent" "T12: no marker file written"

# T13: secretScan disabled in config => today's behaviour, marker written even with a key.
mk main; printf '{"gates":{"secretScan":{"enabled":false}}}' > "$W/.shipgate.json"; commit_file k.txt "k=\"$KEY\""; wm
assert_eq "$RC" "0" "T13: enabled:false => write-marker exits 0"
assert_eq "$([ -f "$(marker)" ] && echo present || echo absent)" "present" "T13: enabled:false => marker written"

# T14: controls.
mk main; commit_file ok.txt "clean"; scan
assert_eq "$RC" "0" "T14a: clean committed change => rc 0"
mk main; scan
assert_eq "$RC" "0" "T14b: nothing new, remote already has everything => rc 0"
mk main; printf 'k="%s"\n' "$KEY" > "$W/old.txt"; git -C "$W" add old.txt; git -C "$W" commit -q -m old
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin; scan
assert_eq "$RC" "0" "T14b: key already on remote main, nothing new => rc 0"
mk main origin noremote; commit_file ok.txt "clean"; scan
assert_eq "$RC" "0" "T14c: no remote, clean => rc 0"
mk main; commit_file ok.txt "clean"; wm
assert_eq "$RC" "0" "T14d: clean write-marker exits 0"
assert_eq "$(jq -r .head "$(marker)" 2>/dev/null || true)" "$(git -C "$W" rev-parse main)" "T14d: marker head is main's tip"
assert_eq "$(jq -r .branch "$(marker)" 2>/dev/null || true)" "main" "T14d: marker branch is main"

# T15: P6.15 families. Detections (S1-S9; S10 is the one already covered) and near-misses. All values synthetic.
r(){ printf "$1%.0s" $(seq 1 "$2"); }
det(){ assert_eq "$(printf '+const k="%s"' "$2" | bash "$SCAN" --stdin >/dev/null 2>&1; echo $?)" "1" "$1"; }
cln(){ assert_eq "$(printf '+const k="%s"' "$2" | bash "$SCAN" --stdin >/dev/null 2>&1; echo $?)" "0" "$1"; }
det "T15 S1 telegram bot token"          "1234567890:$(r A 35)"
det "T15 S2 anthropic sk-ant-"           "sk-ant-api03-$(r A 40)"
det "T15 S3 github fine-grained PAT"     "github_pat_$(r A 40)"
det "T15 S4 npm token"                   "npm_$(r A 36)"
det "T15 S5 sendgrid key"                "SG.$(r A 22).$(r B 43)"
det "T15 S6 gho_"                        "gho_$(r A 36)"
det "T15 S7 ghu_"                        "ghu_$(r A 36)"
det "T15 S8 ghs_"                        "ghs_$(r A 36)"
det "T15 S9 ghr_"                        "ghr_$(r A 36)"
det "T15 S10 ghp_ (already covered)"     "ghp_$(r A 36)"
cln "T15 near-miss telegram, 34-char secret"  "1234567890:$(r A 34)"
cln "T15 near-miss telegram, 7-digit id"      "1234567:$(r A 35)"
cln "T15 near-miss sk-ant-, 19 chars"         "sk-ant-$(r A 19)"
cln "T15 near-miss github_pat_, 35 chars"     "github_pat_$(r A 35)"
cln "T15 near-miss npm_, 35 chars"            "npm_$(r A 35)"
cln "T15 near-miss sendgrid, 21-char id"      "SG.$(r A 21).$(r B 43)"
cln "T15 near-miss gho_, 35 chars"            "gho_$(r A 35)"
cln "T15 near-miss ghx_ is not a family"      "ghx_$(r A 36)"
cln "T15 bare epoch integer"                  "1788676994"
cln "T15 npm_ prefix in prose"                "the npm_ prefix names a token"

# ---- Round-2 amendments (spec-review.md) ----
absent_or_present(){ [ -f "$(marker)" ] && echo present || echo absent; }
# addremote <name>: a second bare remote holding only the base commit (taken before any key commit).
addremote(){ local u="$ROOT/r$N/$1.git"; git init -q --bare "$u"; git -C "$u" fetch -q "$W" "$(git -C "$W" rev-parse --abbrev-ref HEAD):main"
  git -C "$W" remote add "$1" "$u"; git -C "$W" fetch -q "$1"; BU="$u"; }

# T17: remotes origin + backup; the key commit is on backup/main only. /shipgate pushes to origin => it must be scanned.
mk main; addremote backup; commit_file k.txt "k=\"$KEY\""; git -C "$BU" fetch -q "$W" main:main; git -C "$W" fetch -q backup; scan
assert_eq "$RC" "1" "T17: key only on backup/main, unpushed to origin => scan rc 1"
wm
assert_eq "$RC" "1" "T17: write-marker refuses (rc 1)"
assert_eq "$(absent_or_present)" "absent" "T17: no marker written"

# T18: origin/wip/main holds the key commit; origin/main does not. A glob must not treat wip/main as main.
mk main; commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:wip/main; git -C "$W" fetch -q origin; scan
assert_eq "$RC" "1" "T18: key only on origin/wip/main => rc 1"

# T19: invalid UTF-8 before a key line must not hide the key (GNU grep / ugrep treat it as binary). May PASS on macOS BSD grep.
mk main; { printf 'x\377\376y\n'; echo "k=\"$KEY\""; } > "$W/bin.txt"; git -C "$W" add bin.txt; scan
assert_eq "$RC" "1" "T19: invalid UTF-8 line before a key line => rc 1"

# T20: untracked dangling symlink, nested git repo and a directory with a clean file must not make the scan exit 2.
mk main; ln -s /nonexistent/target "$W/dangling"; git init -q "$W/nested"; mkdir "$W/plain"; echo fine > "$W/plain/a.txt"; scan
assert_eq "$RC" "0" "T20: untracked symlink/nested repo/dir, all clean => rc 0"

# T21: /shipgate off sentinel present + key committed => write-marker still writes a marker.
mk main; mkdir -p "$W/.git/shipgate"; : > "$W/.git/shipgate/disabled"; commit_file k.txt "k=\"$KEY\""; wm
assert_eq "$RC" "0" "T21: /shipgate off => write-marker exits 0"
assert_eq "$(absent_or_present)" "present" "T21: /shipgate off => marker written"

# T22: master-only repo, no mainBranch, no origin/HEAD => write-marker exits 2 and names mainBranch.
# Remove origin/HEAD explicitly: where git's default branch is master (GitHub's runners), the fake upstream's HEAD is
# master and git fetch (2.48+) records origin/HEAD, so the premise did not hold and CI failed from 2026-10-27 to 12-04.
mk master; git -C "$W" remote set-head origin -d >/dev/null 2>&1 || true; wm
assert_eq "$RC" "2" "T22: protected branch missing => rc 2"
assert_contains "$OUT" "mainBranch" "T22: stderr tells the user to set mainBranch"

# T23: malformed .shipgate.json + committed key => fail closed (no marker).
mk main; printf '{ not json' > "$W/.shipgate.json"; commit_file k.txt "k=\"$KEY\""; wm
assert_eq "$([ "$RC" -ne 0 ] && echo nonzero || echo zero)" "nonzero" "T23: malformed config + key => non-zero"
assert_eq "$(absent_or_present)" "absent" "T23: malformed config + key => no marker"

# T24 (post-change review, Codex): /shipgate always runs `git push origin <protected>` (SKILL.md step 9), whatever
# branch.main.remote says. With branch.main.remote=backup and the key commit already on backup/main, excluding
# backup's history scanned nothing and the marker blessed a push that sends the key to origin.
mk main; addremote backup; git -C "$W" config branch.main.remote backup
commit_file k.txt "k=\"$KEY\""; git -C "$BU" fetch -q "$W" main:main; git -C "$W" fetch -q backup
scan --marker
assert_eq "$RC" "1" "T24: branch.main.remote=backup, key on backup/main only, origin lacks it => --marker rc 1"
wm
assert_eq "$RC" "1" "T24: write-marker refuses (rc 1)"
assert_eq "$(absent_or_present)" "absent" "T24: no marker written"

# T24b control: the key commit is already on origin/main, so the push to origin sends nothing new => clean.
mk main; addremote backup; git -C "$W" config branch.main.remote backup
commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
scan --marker
assert_eq "$RC" "0" "T24b: key already on origin/main, branch.main.remote=backup => --marker rc 0"

# T25 (post-change review round 2, Codex): origin FETCHES from one repo and PUSHES to another (pushurl).
# origin/main says what the fetch side has, not what the push destination has, so it must not be excluded.
mk main; REL="$ROOT/r$N/release.git"; git init -q --bare "$REL"; git -C "$REL" fetch -q "$W" main:main
git -C "$W" config remote.origin.pushurl "$REL"
commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
scan --marker
assert_eq "$RC" "1" "T25: origin pushurl differs from url, key on origin/main only => --marker rc 1"
wm
assert_eq "$RC" "1" "T25: write-marker refuses (rc 1)"
assert_eq "$(absent_or_present)" "absent" "T25: no marker written"

# T25b control: pushurl set but EQUAL to the fetch url => the normal exclusion still applies => clean.
mk main; git -C "$W" config remote.origin.pushurl "$(git -C "$W" remote get-url origin)"
commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
scan --marker
assert_eq "$RC" "0" "T25b: pushurl equal to url, key already on origin/main => --marker rc 0"

# ---- Post-change review round 3 (Codex; ROUND3-TRIAGE.md) ----
# T26: after `git remote set-url origin <new>`, the old origin/main is stale. The marker scan must ask origin
# again (fetch --prune) rather than trust it: the new destination lacks the key commit.
mk main; PUB="$ROOT/r$N/pub.git"; git init -q --bare "$PUB"; git -C "$PUB" fetch -q "$W" main:main
commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
git -C "$W" remote set-url origin "$PUB"
scan --marker
assert_eq "$RC" "1" "T26: origin re-pointed to a repo lacking the key, stale origin/main => --marker rc 1"
wm
assert_eq "$RC" "1" "T26: write-marker refuses (rc 1)"
assert_eq "$(absent_or_present)" "absent" "T26: no marker written"
# T26b control: re-pointed to a repo that DOES have the key commit => nothing new is sent => clean.
mk main; PUB="$ROOT/r$N/pub.git"; git init -q --bare "$PUB"
commit_file k.txt "k=\"$KEY\""; git -C "$PUB" fetch -q "$W" main:main; git -C "$W" remote set-url origin "$PUB"
scan --marker
assert_eq "$RC" "0" "T26b: origin re-pointed to a repo that has the key commit => --marker rc 0"

# T27: log.showRoot=false hides the ROOT commit's patch from `git log -p`. A key in the root commit of a first push.
N=$((N+1)); W="$ROOT/r$N/work"; UP="$ROOT/r$N/up.git"; git init -q -b main "$W"; git init -q --bare "$UP"
git -C "$W" config user.email t@t; git -C "$W" config user.name t
commit_file k.txt "k=\"$KEY\""; commit_file clean.txt "fine"; git -C "$W" remote add origin "$UP"
git -C "$W" config log.showRoot false
scan --marker
assert_eq "$RC" "1" "T27: key in the root commit, log.showRoot=false => --marker rc 1"

# T28: --stdin must not swallow a read error (stdin is a directory => grep exit 2).
RC=0; OUT=$( bash "$SCAN" --stdin < "$ROOT" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T28: --stdin given an unreadable input => rc 2, never clean"

# T29: write-marker from a SUBDIRECTORY must read the repo root's config: secretScan disabled there => marker written.
# The key sits on release, the branch the root config protects: if the subdirectory read the defaults instead
# (scan enabled), the marker scan would find it and refuse. (Round 5: with the key on main, release was clean
# and a revert of the enablement fix passed every assert.)
mk main; git -C "$W" checkout -q -b release; printf '{"mainBranch":"release","gates":{"secretScan":{"enabled":false}}}\n' > "$W/.shipgate.json"
mkdir -p "$W/src"; echo s > "$W/src/s.txt"; commit_file k.txt "k=\"$KEY\""
rcpt "$W"; RC=0; OUT=$( cd "$W/src" && bash "$SG" write-marker . 2>&1 ) || RC=$?
assert_eq "$RC" "0" "T29: write-marker from src/ honours secretScan.enabled:false at the root"
assert_eq "$(absent_or_present)" "present" "T29: marker written"
assert_eq "$(jq -r .branch "$(marker)" 2>/dev/null)" "release" "T29: the marker names the ROOT config's branch (release), not a fallback"
assert_eq "$(jq -r .head "$(marker)" 2>/dev/null)" "$(git -C "$W" rev-parse refs/heads/release)" "T29: the marker records release's tip"

# T30: the marker scan cannot reach origin => it cannot know what origin already has => rc 2, no marker.
mk main; commit_file k.txt "fine"; git -C "$W" remote set-url origin "$ROOT/r$N/does-not-exist.git"
scan --marker
assert_eq "$RC" "2" "T30: origin unreachable => --marker rc 2"
assert_contains "$OUT" "git fetch origin failed" "T30: stderr names the cause"

# T31: the scanned text cannot be staged in a temp file => rc 2, never a clean pass. macOS mktemp ignores a broken
# TMPDIR, so a failing mktemp is put first on PATH instead (Codex hit this for real inside a read-only sandbox).
FAKE="$ROOT/fakebin"; mkdir -p "$FAKE"; printf '#!/bin/sh\nexit 1\n' > "$FAKE/mktemp"; chmod +x "$FAKE/mktemp"
RC=0; OUT=$( printf '+k="%s"\n' "$KEY" | PATH="$FAKE:$PATH" bash "$SCAN" --stdin 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T31: temp storage unavailable => rc 2"

# T32: `git remote get-url origin` failing must not be read as "no url" (which skipped the push-url check and
# kept trusting origin/main). git itself never fails here, so a wrapper on PATH fails just that one call.
mk main; commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
GW="$ROOT/gitwrap"; mkdir -p "$GW"; REALGIT=$(command -v git)
# T32 fails ONLY the fetch-url lookup; T32b ONLY the push-url lookup. Failing both at once let either check mask
# the other (a mutation removing one survived).
printf '#!/bin/sh\nif [ "$1" = remote ] && [ "$2" = get-url ] && [ "$3" != --push ]; then exit 128; fi\nexec "%s" "$@"\n' "$REALGIT" > "$GW/git"; chmod +x "$GW/git"
RC=0; OUT=$( cd "$W" && PATH="$GW:$PATH" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T32: the fetch-url lookup fails => rc 2, not a scan that trusts origin/main"
printf '#!/bin/sh\nif [ "$1" = remote ] && [ "$2" = get-url ] && [ "$3" = --push ]; then exit 128; fi\nexec "%s" "$@"\n' "$REALGIT" > "$GW/git"; chmod +x "$GW/git"
RC=0; OUT=$( cd "$W" && PATH="$GW:$PATH" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T32b: the push-url lookup fails => rc 2"

# ---- Post-change review round 4 (Codex; ROUND4-TRIAGE.md) ----
# T33: a NARROWED fetch refspec (dev only) + set-url: `git fetch --prune origin` updates/prunes only what the
# user's refspec maps, so origin/main stays stale and excluded the key. The scan must not depend on that config.
mk main; PUB="$ROOT/r$N/pub.git"; git init -q --bare "$PUB"; git -C "$PUB" fetch -q "$W" main:main; git -C "$PUB" fetch -q "$W" main:dev
commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
git -C "$W" config remote.origin.fetch '+refs/heads/dev:refs/remotes/origin/dev'; git -C "$W" remote set-url origin "$PUB"
scan --marker
assert_eq "$RC" "1" "T33: narrowed fetch refspec + set-url, stale origin/main => --marker rc 1"

# T34: an untracked Latin-1 text file with no secret must not block every /shipgate (sed: illegal byte sequence).
mk main; printf '\351tude\n' > "$W/note.txt"
RC=0; OUT=$( cd "$W" && LC_ALL=en_US.UTF-8 bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "0" "T34: untracked Latin-1 note, no secret, UTF-8 locale => rc 0"

# T35: the scan file cannot be opened for writing => rc 2. Before: `grep >> file` failing to open returned 1,
# which add() read as "no + lines", and the final match ran over an empty file => clean.
# Only the FIRST temp file (the scan file) is read-only; the rest are normal, so nothing else fails first.
RO="$ROOT/robin"; mkdir -p "$RO" "$ROOT/rofiles"
printf '#!/bin/sh\nf=$(/usr/bin/mktemp "%s/ro.XXXXXX") || exit 1\nif [ ! -e "%s/.first" ]; then : > "%s/.first"; chmod 444 "$f"; fi\necho "$f"\n' "$ROOT/rofiles" "$ROOT/rofiles" "$ROOT/rofiles" > "$RO/mktemp"; chmod +x "$RO/mktemp"
RC=0; OUT=$( printf '+k="%s"\n' "$KEY" | PATH="$RO:$PATH" bash "$SCAN" --stdin 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T35: scan file not writable => rc 2, never clean"

# T36: a cleanup failure at exit must not turn a clean scan (0) into 1, the "secret found" code. The fake
# mktemp makes each file in its own directory and then locks that directory, so the trap's rm fails.
LK="$ROOT/lockbin"; mkdir -p "$LK" "$ROOT/locked"
printf '#!/bin/sh\nd=$(/usr/bin/mktemp -d "%s/d.XXXXXX") || exit 1\nf="$d/f"; : > "$f" || exit 1; chmod 555 "$d"; echo "$f"\n' "$ROOT/locked" > "$LK/mktemp"; chmod +x "$LK/mktemp"
RC=0; OUT=$( printf '+const x = 2\n' | PATH="$LK:$PATH" bash "$SCAN" --stdin 2>&1 ) || RC=$?
chmod -R u+rwX "$ROOT/locked"
assert_eq "$RC" "0" "T36: clean input, cleanup rm fails => still rc 0, not 1"

# ---- Post-change review round 5 (Codex; ROUND5-FIXES.md) ----
# T37: `git replace` swaps the key commit for a clean one in what `git log` shows, but the branch still points at
# the original and a push sends the original objects. The scan must read the real commits.
mk main; commit_file k.txt "k=\"$KEY\""; S=$(git -C "$W" rev-parse HEAD)
git -C "$W" replace "$S" "$(git -C "$W" commit-tree "$(git -C "$W" rev-parse HEAD~1^{tree})" -p HEAD~1 -m key)"
scan --marker
assert_eq "$RC" "1" "T37: key commit hidden behind a replace ref => --marker rc 1"
wm
assert_eq "$RC" "1" "T37: write-marker refuses (rc 1)"
assert_eq "$(absent_or_present)" "absent" "T37: no marker written"
# T37b: same, default scan, with the index and worktree matching the replacement so only the history holds the key.
git -C "$W" read-tree HEAD; rm -f "$W/k.txt"; scan
assert_eq "$RC" "1" "T37b: replace ref, key only in history => default scan rc 1"

# T38: the marker fetch must not move the user's tracking refs (refs/remotes/origin/*): it fetches into its own
# namespace only. Before: the configured remote.origin.fetch mapping also updated them.
mk main; commit_file ok.txt "clean"; git -C "$UP" fetch -q "$W" main:main main:other; B=$(git -C "$W" rev-parse refs/remotes/origin/main)
scan --marker
assert_eq "$RC" "0" "T38: clean push => --marker rc 0"
assert_eq "$(git -C "$W" rev-parse refs/remotes/origin/main)" "$B" "T38: refs/remotes/origin/main not moved by the marker fetch"
assert_eq "$(git -C "$W" rev-parse -q --verify refs/remotes/origin/other >/dev/null && echo created || echo absent)" "absent" "T38: refs/remotes/origin/other not created"
assert_eq "$(git -C "$W" rev-parse -q --verify refs/shipgate/scan/origin/other >/dev/null && echo present || echo absent)" "present" "T38: the scan namespace was filled"

# T39: a new repo, no commit yet, origin set. The default scan must still scan staged and untracked content and
# exit 0 when clean (before: `git log HEAD` failed => rc 2 and the first /shipgate could not start).
N=$((N+1)); W="$ROOT/r$N/work"; UP="$ROOT/r$N/up.git"; git init -q -b main "$W"; git init -q --bare "$UP"
git -C "$W" remote add origin "$UP"; echo fine > "$W/a.txt"; git -C "$W" add a.txt; scan
assert_eq "$RC" "0" "T39: unborn branch + origin, clean staged file => rc 0"
printf 'k="%s"\n' "$KEY" > "$W/s.txt"; git -C "$W" add s.txt; scan
assert_eq "$RC" "1" "T39: unborn branch + origin, staged key => rc 1"
git -C "$W" rm -q --cached s.txt; scan
assert_eq "$RC" "1" "T39: unborn branch + origin, untracked key => rc 1"
scan --marker
assert_eq "$RC" "2" "T39: --marker still refuses when the protected branch does not exist yet"
assert_contains "$OUT" "no local branch" "T39: --marker names the missing branch"

# T40: --prune must drop a scan-namespace ref the CURRENT origin lacks. The first marker scan fills
# refs/shipgate/scan/origin/main with the key commit (origin has it); origin is then re-pointed at a repo with no
# main. Without --prune the stale namespace ref still excluded the key.
mk main; commit_file k.txt "k=\"$KEY\""; git -C "$UP" fetch -q "$W" main:main; scan --marker
assert_eq "$RC" "0" "T40 setup: key commit already on origin => --marker rc 0"
assert_eq "$(git -C "$W" rev-parse refs/shipgate/scan/origin/main)" "$(git -C "$W" rev-parse main)" "T40 setup: scan namespace holds the key commit"
PUB="$ROOT/r$N/pub.git"; git init -q --bare "$PUB"; git -C "$W" branch -q basebr main~1; git -C "$PUB" fetch -q "$W" basebr:dev; git -C "$W" remote set-url origin "$PUB"
scan --marker
assert_eq "$RC" "1" "T40: origin re-pointed at a repo without main, stale scan ref => --marker rc 1"

# T41: the untracked-file list cannot be read (it exists but is write-only) => rc 2. Before: the loop's input
# redirection failed and the scan carried on as clean (rc 0). The third temp file is the list.
mk main; printf 'k="%s"\n' "$KEY" > "$W/u.txt"; WO="$ROOT/wobin"; mkdir -p "$WO" "$ROOT/wofiles"
printf '#!/bin/sh\nf=$(/usr/bin/mktemp "%s/t.XXXXXX") || exit 1\n[ "$(ls "%s" | wc -l)" -eq 3 ] && chmod 200 "$f"\necho "$f"\n' "$ROOT/wofiles" "$ROOT/wofiles" > "$WO/mktemp"; chmod +x "$WO/mktemp"
RC=0; OUT=$( cd "$W" && PATH="$WO:$PATH" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T41: untracked-file list unreadable => rc 2, never clean or a match"
assert_contains "$OUT" "untracked" "T41: stderr names the untracked-file list"
# T41b: the list stops part-way (a read ends early) => rc 2. A fake sed empties the list on its first call, so the
# loop sees end-of-file after one entry; the key in the second untracked file was never read => it read as clean.
mk main; echo fine > "$W/a.txt"; printf 'k="%s"\n' "$KEY" > "$W/z.txt"; TB="$ROOT/trbin"; mkdir -p "$TB" "$ROOT/trfiles"
printf '#!/bin/sh\nf=$(/usr/bin/mktemp "%s/t.XXXXXX") || exit 1\necho "$f" >> "%s/log"\necho "$f"\n' "$ROOT/trfiles" "$ROOT/trfiles" > "$TB/mktemp"
printf '#!/bin/sh\nif [ ! -e "%s/done" ]; then : > "%s/done"; : > "$(/usr/bin/sed -n 3p "%s/log")"; fi\nexec /usr/bin/sed "$@"\n' "$ROOT/trfiles" "$ROOT/trfiles" "$ROOT/trfiles" > "$TB/sed"
chmod +x "$TB/mktemp" "$TB/sed"
RC=0; OUT=$( cd "$W" && PATH="$TB:$PATH" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "T41b: untracked-file list read ends early => rc 2, never clean"

# T42 (N1): an abort on an unset name (set -u) reaches the EXIT trap under bash 3.2 with the status of the last
# command before it, so the scan exited 0 ("clean") or 1 ("secret found") without finishing. Only the final verdict
# may say 0 or 1. Seam: a copy of the scanner beside a fake lib/config.sh that reads an unset name when sourced.
mk main; printf 'k="%s"\n' "$KEY" > "$W/u.txt"; CP="$ROOT/n1copy"; mkdir -p "$CP/lib"; cp "$SCAN" "$CP/secret-scan.sh"
cp "$DIR/../lib/archive-scan.sh" "$CP/lib/"   # v0.5.14: the scanner sources it
n1(){ printf '%s\nsg_protected_branches(){ echo main; }\n' "$1" > "$CP/lib/config.sh"
  RC=0; OUT=$( cd "$W" && env -u SG_T42_UNSET ${2:+"$2"} bash "$CP/secret-scan.sh" 2>&1 ) || RC=$?; }
n1 'true; : "$SG_T42_UNSET"'
assert_eq "$RC" "2" "T42: abort after a passing command => rc 2, never 0 (clean)"
n1 'false || : "$SG_T42_UNSET"'
assert_eq "$RC" "2" "T42: abort after a failing command => rc 2, never 1 (secret found)"
n1 'true; : "$SG_T42_UNSET"' DONE=1
assert_eq "$RC" "2" "T42: an inherited DONE=1 in the environment does not let an abort exit 0"
n1 ':'
assert_eq "$RC" "1" "T42 control: the same copy with a working config still finds the untracked key"

# T43: a block names WHERE the match is, and never prints the matched value. Before: only "SECRET MATCH: /<pattern>/",
# so a session could not tell which file tripped it (understudy, 2026-10-27: an untracked file of fake keys).
masked(){ case "$OUT" in *"$KEY"*) echo leaked;; *) echo masked;; esac; }
mk main; mkdir -p "$W/sub dir"; printf 'one\ntwo\nk="%s"\n' "$KEY" > "$W/sub dir/fx.txt"; scan
assert_eq "$RC" "1" "T43: untracked key => rc 1"
assert_contains "$OUT" "untracked file sub dir/fx.txt, line 3" "T43: names the untracked file and line"
assert_eq "$(masked)" "masked" "T43: the matched value is never printed (untracked)"
mk main; mkdir -p "$W/src"; commit_file src/c.txt "k=\"$KEY\""; scan
assert_contains "$OUT" "commit this push would send: b/src/c.txt" "T43: names the file of an unpushed committed key"
assert_eq "$(masked)" "masked" "T43: the matched value is never printed (commit)"
scan --marker
assert_eq "$RC" "1" "T43: --marker still rc 1"
assert_contains "$OUT" "commit this push would send: b/src/c.txt" "T43: --marker names the file too"
mk main; printf 'k="%s"\n' "$KEY" > "$W/st.txt"; git -C "$W" add st.txt; printf 'k="%s"\n' "$KEY" >> "$W/base.txt"; scan
assert_contains "$OUT" "where: staged change: b/st.txt" "T43: names a staged file"
assert_contains "$OUT" "unstaged change: b/base.txt" "T43: names an unstaged tracked file"
assert_eq "$(masked)" "masked" "T43: the matched value is never printed (staged, unstaged)"
RC=0; OUT=$( printf '+k="%s"\n' "$KEY" | bash "$SCAN" --stdin 2>&1 ) || RC=$?
assert_contains "$OUT" "where: standard input" "T43: --stdin says standard input"
mk main; for i in 1 2 3 4 5 6 7; do printf 'k="%s"\n' "$KEY" > "$W/f$i.txt"; done; scan
assert_contains "$OUT" "2 more not shown" "T43: at most 5 places per pattern, the rest counted"
# Finding the file is best effort: if it fails, the verdict must not change. A fake awk that always fails.
mk main; printf 'k="%s"\n' "$KEY" > "$W/u.txt"; AB="$ROOT/awkbin"; mkdir -p "$AB"
printf '#!/bin/sh\nexit 3\n' > "$AB/awk"; chmod +x "$AB/awk"
RC=0; OUT=$( cd "$W" && PATH="$AB:$PATH" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "1" "T43: locating fails => still rc 1 (secret found), never 0 or 2"
assert_contains "$OUT" "could not tell which file" "T43: says it could not locate the match"
# T43b (Codex r7): a reader that stops after the SECRET MATCH line (head -n 1). The "where" lines then hit a closed
# pipe; that must not kill the scanner (SIGPIPE, 141) and change the verdict. Seven places, so the "more not shown"
# line is written too (with five or fewer only sed died, not the shell). A slow awk makes head exit first.
mk main; for i in 1 2 3 4 5 6 7; do printf 'k="%s"\n' "$KEY" > "$W/f$i.txt"; done
SB="$ROOT/slowawk"; mkdir -p "$SB"; printf '#!/bin/sh\nsleep 1\nexec /usr/bin/awk "$@"\n' > "$SB/awk"; chmod +x "$SB/awk"
RC=$( set +e; ( cd "$W" && PATH="$SB:$PATH" bash "$SCAN" 2>/dev/null ) | head -n 1 >/dev/null; echo "${PIPESTATUS[0]}" )
assert_eq "$RC" "1" "T43b: reader closes after the first line => still rc 1, never killed by SIGPIPE"
# T43c (Codex r7b): an added line "++ <key>" shows in the diff as "+++ <key>", which looks like a file header. The
# message must not print it as a file name: the value would leak through the "where" line.
mk main; printf '++ %s\n' "$KEY" > "$W/pp.txt"; git -C "$W" add pp.txt; scan
assert_eq "$RC" "1" "T43c: header look-alike key => rc 1"
assert_eq "$(masked)" "masked" "T43c: a header look-alike holding a key is never printed"
assert_contains "$OUT" "name hidden" "T43c: says the name was hidden"

# T16 is the unchanged secret_test.sh; run it separately and it must still pass.
assert_summary
