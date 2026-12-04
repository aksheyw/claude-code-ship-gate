#!/usr/bin/env bash
# v0.5.12: CI before merge. With gates.ci enabled, write-marker refuses (exit 5) unless the build server passed on the
# exact content being shipped. ci-wait waits for the GitHub Actions runs of a pushed commit and records a CI receipt.
# Why (2026-12-04): dev CI was red on main from 2026-10-27 to 2026-12-03 while every local run passed; CI only ran
# after the change was already on main. gh is replaced by a stub on PATH, so no network is used.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; SG="$DIR/../ship-gate.sh"
GCFG_TEST="$(mktemp -u)"; export SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST"
ROOT=$(mktemp -d); N=0
export SHIPGATE_CI_POLL_SECONDS=0 SHIPGATE_CI_TIMEOUT_SECONDS=2
# Stub gh: prints $GH_DIR/<k>.json for the k-th call (the last file repeats); logs its arguments to $GH_DIR/log.
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_DIR/log"
c=$(cat "$GH_DIR/count" 2>/dev/null || echo 0); c=$((c+1)); echo "$c" > "$GH_DIR/count"
[ -f "$GH_DIR/fail" ] && { echo "gh: boom" >&2; exit 1; }
f="$GH_DIR/$c.json"; [ -f "$f" ] || f=$(ls "$GH_DIR"/*.json 2>/dev/null | sort -n | tail -1)
cat "$f"
STUB
chmod +x "$ROOT/bin/gh"; export PATH="$ROOT/bin:$PATH"
CFG='{"mainBranch":"main","gates":{"secretScan":{"enabled":false},"codeReview":{"enabled":false},"security":{"enabled":false},"ci":{"enabled":true}}}'
mk(){ N=$((N+1)); W="$ROOT/r$N/work"; export GH_DIR="$ROOT/r$N/gh"; mkdir -p "$W" "$GH_DIR"
  git init -q -b main "$W"; printf '%s\n' "$CFG" > "$W/.shipgate.json"; echo base > "$W/base.txt"
  git -C "$W" add -A; git -C "$W" commit -q -m base; git -C "$W" remote add origin https://github.com/o/r.git; }
code(){ printf '%s\n' "$2" > "$W/$1"; git -C "$W" add -A; git -C "$W" commit -q -m "change $1"; }
sha(){ git -C "$W" rev-parse "${1:-HEAD}"; }
run(){ printf '{"databaseId":%s,"workflowName":"%s","status":"%s","conclusion":"%s","createdAt":"%s","headSha":"%s","url":"https://github.com/o/r/actions/runs/%s"}' "$1" "$2" "$3" "$4" "$5" "$6" "$1"; }
runs(){ local k="$1"; shift; local IFS=,; printf '[%s]\n' "$*" > "$GH_DIR/$k.json"; }
cw(){ RC2=0; OUT2=$(cd "$W" && bash "$SG" ci-wait . "$@" 2>&1) || RC2=$?; }
wm(){ RC=0; OUT=$(bash "$SG" write-marker "$W" false 2>&1) || RC=$?; }
marker(){ [ -f "$W/.git/shipgate/last-pass.json" ] && echo present || echo absent; }
rcpt(){ [ -f "$W/.git/shipgate/ci.json" ] && echo yes || echo no; }
nz(){ [ "$1" -ne 0 ] && echo refused || echo ok; }
OFFCFG='{"mainBranch":"main","gates":{"secretScan":{"enabled":false},"codeReview":{"enabled":false},"security":{"enabled":false},"ci":{"enabled":false}}}'
NOCFG='{"mainBranch":"main","gates":{"secretScan":{"enabled":false},"codeReview":{"enabled":false},"security":{"enabled":false}}}'

mk; printf '%s\n' "$OFFCFG" > "$W/.shipgate.json"; code app.js 1; wm
assert_eq "$RC" "0" "C1: ci disabled => write-marker needs no CI receipt"
mk; printf '%s\n' "$NOCFG" > "$W/.shipgate.json"; code app.js 1; wm
assert_eq "$RC" "0" "C1b: no ci key => off by default"
mk; code app.js 1; wm
assert_eq "$RC" "5" "C2: ci enabled, no CI receipt => write-marker exits 5"
assert_eq "$(marker)" "absent" "C2b: no marker written"
assert_contains "$OUT" "ci-wait" "C2c: the message names ci-wait"
assert_contains "$OUT" "Next step:" "C2d: the message gives a next step"
mk; code app.js 1; S=$(sha); runs 1 "$(run 11 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$RC2" "0" "C3: CI passed on this commit => ci-wait succeeds"
assert_eq "$(rcpt)" "yes" "C3b: a CI receipt is recorded"
assert_contains "$(cat "$GH_DIR/log")" "--commit $S" "C3c: gh is asked about this exact commit"
assert_contains "$(cat "$GH_DIR/log")" "-R o/r" "C3d: gh is pointed at origin's GitHub repo"
wm
assert_eq "$RC" "0" "C3e: matching CI receipt => write-marker writes"
assert_eq "$(marker)" "present" "C3f: marker written"
mk; code app.js 1; S=$(sha); runs 1 "$(run 12 CI completed failure 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C4: CI failed => ci-wait fails"
assert_contains "$OUT2" "actions/runs/12" "C4b: the message links the failed run"
assert_eq "$(rcpt)" "no" "C4c: no CI receipt after a failure"
wm
assert_eq "$RC" "5" "C4d: write-marker refuses after a CI failure"
mk; code app.js 1; S=$(sha); runs 1 "$(run 13 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
rm -f "$GH_DIR"/*.json "$GH_DIR/count"; runs 1 "$(run 13 CI completed failure 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(rcpt)" "no" "C4e: a later failed ci-wait clears an earlier CI receipt"
mk; code app.js 1; S=$(sha); runs 1 "$(run 14 CI completed success 2026-12-04T10:00:00Z "$S")"; cw; code app.js 2; wm
assert_eq "$RC" "5" "C5: code changed after CI passed => write-marker exits 5"
assert_contains "$OUT" "$(git -C "$W" rev-parse --short=12 HEAD)" "C5b: the message names the commit that needs CI"
mk; code app.js 1; S=$(sha); runs 1 "$(run 15 CI in_progress '' 2026-12-04T10:00:00Z "$S")"; runs 2 "$(run 15 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$RC2" "0" "C6: a run still going, then passing => ci-wait waits and succeeds"
assert_eq "$([ "$(cat "$GH_DIR/count")" -ge 2 ] && echo waited || echo once)" "waited" "C6b: gh was asked again while the run was going"
mk; code app.js 1; printf '[]\n' > "$GH_DIR/1.json"; cw
assert_eq "$(nz "$RC2")" "refused" "C7: no CI run appears => ci-wait fails"
assert_contains "$OUT2" "git push" "C7b: the message says to push the commit"
mk; code app.js 1; mkdir -p "$ROOT/nogh"; for t in git jq bash env cat date mktemp awk sort sed tr head tail dirname rm mv mkdir printf grep sleep basename comm wc cut; do p=$(command -v "$t") && ln -sf "$p" "$ROOT/nogh/$t"; done
RC2=0; OUT2=$(cd "$W" && PATH="$ROOT/nogh" bash "$SG" ci-wait . 2>&1) || RC2=$?
assert_eq "$(nz "$RC2")" "refused" "C8: gh missing => ci-wait fails"
assert_contains "$OUT2" "gh" "C8b: the message names gh"
mk; code app.js 1; S=$(sha); runs 1 "$(run 16 CI completed success 2026-12-04T10:00:00Z "$S")" "$(run 17 Lint completed failure 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C9: one workflow failed => ci-wait fails"
assert_contains "$OUT2" "Lint" "C9b: the message names the failed workflow"
mk; code app.js 1; S=$(sha); runs 1 "$(run 18 CI completed failure 2026-12-04T09:00:00Z "$S")" "$(run 19 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$RC2" "0" "C9c: an older failed run, a newer passing run of the same workflow => the newest counts"
mk; code app.js 1; mkdir -p "$W/.git/shipgate"; : > "$W/.git/shipgate/disabled"; wm
assert_eq "$RC" "0" "C10: /shipgate off => no CI receipt needed"
mk; git -C "$W" checkout -q -b feature; code app.js feat; S=$(sha); runs 1 "$(run 20 CI completed success 2026-12-04T10:00:00Z "$S")"; cw feature
git -C "$W" checkout -q main; git -C "$W" merge -q --no-ff feature -m merge; wm
assert_eq "$RC" "0" "C11: CI passed on the branch, merged unchanged into main => write-marker writes"
mk; code app.js 1; printf 'not json\n' > "$GH_DIR/1.json"; cw
assert_eq "$(nz "$RC2")" "refused" "C12: gh prints garbage => ci-wait fails"
assert_eq "$(rcpt)" "no" "C12b: no CI receipt"
mk; code app.js 1; : > "$GH_DIR/fail"; printf '[]\n' > "$GH_DIR/1.json"; cw
assert_eq "$(nz "$RC2")" "refused" "C12c: gh itself fails => ci-wait fails"
assert_eq "$(cat "$GH_DIR/count")" "1" "C12e: a gh failure stops ci-wait at once (no waiting it out)"
mk; code app.js 1; S=$(sha); runs 1 "$(run 21 CI completed success 2026-12-04T10:00:00Z "$S")"; cw; printf '{bad' > "$W/.git/shipgate/ci.json"; wm
assert_eq "$RC" "5" "C13: a corrupt CI receipt => write-marker exits 5"
mk; code app.js 1; S=$(sha); runs 1 "$(run 22 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
jq '.ts = 1000' "$W/.git/shipgate/ci.json" > "$W/t.json" && mv "$W/t.json" "$W/.git/shipgate/ci.json"; wm
assert_eq "$RC" "5" "C14: a CI receipt older than a day => write-marker exits 5"
mk; git -C "$W" remote set-url origin https://gitlab.com/o/r.git; code app.js 1; cw
assert_eq "$(nz "$RC2")" "refused" "C15: origin is not on GitHub => ci-wait fails"
assert_contains "$OUT2" "GitHub" "C15b: the message says it needs GitHub"
mk; git -C "$W" remote set-url origin git@github.com:o/r.git; code app.js 1; S=$(sha); runs 1 "$(run 23 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$RC2" "0" "C15c: an ssh GitHub origin works"
assert_contains "$(cat "$GH_DIR/log")" "-R o/r" "C15d: the ssh url is read as o/r"
mk; code app.js 1; S=$(sha); runs 1 "$(run 24 CI in_progress '' 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C16: still running at the time limit => ci-wait fails"
assert_contains "$OUT2" "still running" "C16b: the message says it is still running"
mk; code app.js 1; S=$(sha); runs 1 "$(run 25 CI completed skipped 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C17: every run skipped (nothing passed) => ci-wait fails"
mk; code app.js 1; S=$(sha); runs 1 "$(run 26 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
jq '.tree = "0000000000000000000000000000000000000000"' "$W/.git/shipgate/ci.json" > "$W/t.json" && mv "$W/t.json" "$W/.git/shipgate/ci.json"; wm
assert_eq "$RC" "5" "C18: a CI receipt for other content => write-marker exits 5"
mk; code app.js 1; runs 1 "$(run 27 CI completed success 2026-12-04T10:00:00Z 0000000000000000000000000000000000000000)"; cw
assert_eq "$(nz "$RC2")" "refused" "C19: gh lists a run for another commit => it does not count"
mk; code app.js 1; printf '{"message":"Not Found"}\n' > "$GH_DIR/1.json"; cw
assert_contains "$OUT2" "could not read the list of CI runs" "C12d: gh prints JSON that is not a list => ci-wait says it cannot read it"
mk; code app.js 1; S=$(sha); runs 1 "$(run 28 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
jq '.conclusion = "failure"' "$W/.git/shipgate/ci.json" > "$W/t.json" && mv "$W/t.json" "$W/.git/shipgate/ci.json"; wm
assert_eq "$RC" "5" "C20: a CI receipt that does not say success => write-marker exits 5"
mk; code app.js 1; printf '{bad json' > "$W/.shipgate.json"; RC3=0
( SHIPGATE_HERE="$DIR/.."; . "$DIR/../lib/config.sh"; . "$DIR/../lib/marker.sh"; . "$DIR/../lib/ci.sh"; sg_ci_check "$W" main ) >/dev/null 2>&1 || RC3=$?
assert_eq "$(nz "$RC3")" "refused" "C21: a config that cannot be read counts as CI enabled (fail closed)"
mk; code app.js 1; S=$(sha); runs 1 "$(run 29 Lint completed success 2026-12-04T10:00:00Z "$S")"; runs 2 "$(run 29 Lint completed success 2026-12-04T10:00:00Z "$S")" "$(run 30 Tests completed failure 2026-12-04T10:00:05Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C22: one workflow finished before another appeared, which then failed => ci-wait fails"
assert_contains "$OUT2" "Tests" "C22b: the message names the late workflow"
mk; code app.js 1; S=$(sha); runs 1 "$(run 31 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$([ "$(cat "$GH_DIR/count")" -ge 2 ] && echo confirmed || echo once)" "confirmed" "C23: a finished set is confirmed by a second look before passing"
mk; git -C "$W" remote set-url origin https://github.com/o/r.git/; code app.js 1; S=$(sha); runs 1 "$(run 32 CI completed success 2026-12-04T10:00:00Z "$S")"; cw
assert_contains "$(cat "$GH_DIR/log")" "-R o/r " "C24: an origin url ending in .git/ is read as o/r"
run2(){ printf '{"databaseId":%s,"workflowDatabaseId":%s,"workflowName":"CI","status":"completed","conclusion":"%s","createdAt":"%s","headSha":"%s","url":"https://github.com/o/r/actions/runs/%s"}' "$1" "$2" "$3" "$4" "$5" "$1"; }
mk; code app.js 1; S=$(sha); runs 1 "$(run2 33 701 failure 2026-12-04T09:00:00Z "$S")" "$(run2 34 702 success 2026-12-04T10:00:00Z "$S")"; cw
assert_eq "$(nz "$RC2")" "refused" "C25: two different workflows share a name; the older one failed => ci-wait fails"
mk; code app.js 1; S=$(sha); NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ); runs 1 "$(run 35 CI completed success "$NOW" "$S")"
RC2=0; OUT2=$(cd "$W" && SHIPGATE_CI_SETTLE_SECONDS=3600 bash "$SG" ci-wait . 2>&1) || RC2=$?
assert_eq "$(nz "$RC2")" "refused" "C26: the runs are newer than the settle time => ci-wait does not pass yet"
assert_contains "$OUT2" "settled" "C26b: the message says the list has not settled"
rm -rf "$ROOT" "$GCFG_TEST"
assert_summary
