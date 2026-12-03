#!/usr/bin/env bash
# v0.5.9 (N12): after a machine restore, settings.json can point the push-block hook at a script that is not there.
# The hook then never runs and pushes to main are not gated, silently (claude-harness S10-42). doctor now says so.
# doctor is advisory: it always exits 0.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; SG="$DIR/../ship-gate.sh"
REPO=$(mktemp -d); git -C "$REPO" init -q
doc(){ HOME="$1" bash "$SG" doctor "$REPO" 2>&1; }
H1=$(mktemp -d); mkdir -p "$H1/.claude" "$H1/gate"; : > "$H1/gate/check-push.sh"
jq -n --arg c "bash \"$H1/gate/check-push.sh\"" '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]}}' > "$H1/.claude/settings.json"
O1=$(doc "$H1")
assert_contains "$O1" "push-block hook installed" "N12: hook path exists => pass line"
case "$O1" in *"no push-block hook found"*) assert_eq "both" "one" "N12: a found hook is not also reported missing" ;; *) assert_eq ok ok "N12: a found hook is not also reported missing" ;; esac
H2=$(mktemp -d); mkdir -p "$H2/.claude"
jq -n --arg c "bash \"$H2/gone dir/check-push.sh\"" '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]}}' > "$H2/.claude/settings.json"
O2=$(doc "$H2")
assert_contains "$O2" "push-block hook points at a missing script: $H2/gone dir/check-push.sh." "N12: missing hook script => WARN naming the extracted path (spaces kept)"
assert_contains "$O2" "NOT gated" "N12: ...and says pushes are not gated"
H3=$(mktemp -d); mkdir -p "$H3/.claude"; echo '{}' > "$H3/.claude/settings.json"
O3=$(doc "$H3")
assert_contains "$O3" "no push-block hook found" "N12: no hook and no plugin => WARN"
H4=$(mktemp -d); mkdir -p "$H4/.claude/plugins"; echo '{}' > "$H4/.claude/settings.json"
echo '{"version":2,"plugins":{"ship-gate@ship-gate":[{"scope":"user"}]}}' > "$H4/.claude/plugins/installed_plugins.json"
O4=$(doc "$H4")
assert_contains "$O4" "installed as a plugin" "N12: plugin install => pass line"
H5=$(mktemp -d); mkdir -p "$H5/.claude"; echo 'not json' > "$H5/.claude/settings.json"
O5=$(doc "$H5"); RC5=0; HOME="$H5" bash "$SG" doctor "$REPO" >/dev/null 2>&1 || RC5=$?
assert_contains "$O5" "could not read" "N12: unreadable settings.json => WARN, not silence"
assert_eq "$RC5" "0" "N12: doctor still exits 0 (advisory)"
H6=$(mktemp -d)
assert_contains "$(doc "$H6")" "no push-block hook found" "N12: no settings.json at all => WARN"
H7=$(mktemp -d); mkdir -p "$H7/.claude" "$H7/my gate"; : > "$H7/my gate/check-push.sh"
jq -n --arg c "bash '$H7/my gate/check-push.sh'" '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]}}' > "$H7/.claude/settings.json"
assert_contains "$(doc "$H7")" "push-block hook installed: $H7/my gate/check-push.sh" "N12: a single-quoted path with spaces is read whole"
H8=$(mktemp -d); mkdir -p "$H8/.claude" "$H8/gate"; : > "$H8/gate/check-push.sh"
jq -n --arg c "bash \"$H8/gate/check-push.sh\"" '{hooks:{PostToolUse:[{matcher:"Bash",hooks:[{type:"command",command:$c}]}]}}' > "$H8/.claude/settings.json"
O8=$(doc "$H8")
assert_contains "$O8" "no push-block hook found" "N12: a check-push.sh wired only as PostToolUse does not count"
RC9=0; env -u HOME /bin/bash "$SG" doctor "$REPO" >/dev/null 2>&1 || RC9=$?
assert_eq "$RC9" "0" "N12: HOME unset => doctor still exits 0"
assert_summary
