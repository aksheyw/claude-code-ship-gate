#!/usr/bin/env bash
# v0.5.15 (K1): the push hook judges the repo being PUSHED, not the session folder.
# Spec: docs/reviews/2026-12-05-v0515-k1/DESIGN.md (12 test groups). Hermetic: a temp global config path,
# repos in mktemp dirs, the hook run from a chosen process folder, with an optional .cwd in the JSON.
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; CP="$DIR/../check-push.sh"
GCFG_TEST="$(mktemp -u)"
TOP=$(cd "$(mktemp -d)" && pwd -P)
mkrepo(){ # mkrepo <dir> <gated:1|0> [branch]
  mkdir -p "$1"; git -C "$1" init -q; git -C "$1" commit -q --allow-empty -m init; git -C "$1" branch -M main
  [ "$2" = 1 ] && printf '{"mainBranch":"main"}' > "$1/.shipgate.json"
  [ -n "${3:-}" ] && git -C "$1" checkout -q -b "$3"
  return 0; }
mark(){ mkdir -p "$1/.git/shipgate"; printf '{"head":"%s","branch":"main","ts":%s,"hotfix":false}' "$(git -C "$1" rev-parse main)" "$(date +%s)" > "$1/.git/shipgate/last-pass.json"; }
# hook <process folder> <command> [json cwd]
# The command goes to jq on stdin, not as an argument: Linux caps one argument at 128 KB (T26, T27 are ~200 KB).
hook(){ ( cd "$1" && printf '%s' "$2" | jq -Rsc --arg w "${3:-}" '{tool_input:{command:.}} + (if $w == "" then {} else {cwd:$w} end)' \
          | SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1 ); }

G1="$TOP/g1";            mkrepo "$G1" 1            # gated, on main, no marker
G2="$TOP/g2";            mkrepo "$G2" 1 feat/x     # gated, on feat/x
U="$TOP/u";              mkrepo "$U" 0             # not gated, on main
N="$TOP/n";              mkdir -p "$N"             # not a repo
SP="$TOP/with space";    mkrepo "$SP/gated repo" 1; mkrepo "$SP/plain repo" 0

# 1. Unchanged: session repo gated, on main, no marker.
assert_contains "$(hook "$G1" 'git push origin main')" "deny" "T1: gated session on main, git push origin main => deny"
assert_contains "$(hook "$G1" 'git push origin main')" "No ship-gate pass" "T1: the deny is the usual no-pass deny"

# 2. From a NON-repo folder, the target is gated => deny (fail-open before v0.5.15).
assert_contains "$(hook "$N" "git -C '$G1' push origin main")"   "deny" "T2: non-repo session, git -C <gated> push origin main => deny"
assert_contains "$(hook "$N" "cd '$G1' && git push origin main")" "deny" "T2: non-repo session, cd <gated> && git push origin main => deny"
assert_contains "$(hook "$N" "git -C '$G1' push")"                "deny" "T2b: non-repo session, bare git -C <gated on main> push => deny (current branch read from the target)"

# 3. From an UNGATED repo, the same two commands => deny.
assert_contains "$(hook "$U" "git -C '$G1' push origin main")"   "deny" "T3: ungated session, git -C <gated> push origin main => deny"
assert_contains "$(hook "$U" "cd '$G1' && git push origin main")" "deny" "T3: ungated session, cd <gated> && git push origin main => deny"

# 4. From a gated repo on main, a feature-branch push of ANOTHER gated repo => allow (the 2026-12-05 case).
assert_eq "$(hook "$G1" "git -C '$G2' push origin feat/x")"    "" "T4: gated session on main, git -C <other gated on feat/x> push origin feat/x => allow"
assert_eq "$(hook "$G1" "cd '$G2' && git push origin feat/x")" "" "T4: gated session on main, cd <other gated> && git push origin feat/x => allow"

# 5. From a gated repo, a push of an UNGATED repo's main => allow.
assert_eq "$(hook "$G1" "git -C '$U' push origin main")" "" "T5: gated session, git -C <ungated> push origin main => allow"

# 6. Relative paths resolve against the base folder.
assert_contains "$(hook "$N" 'cd ../g1 && git push origin main')" "deny" "T6: non-repo session, cd ../g1 (gated) && git push origin main => deny"
assert_eq "$(hook "$G1" 'cd ../u && git push origin main')"       ""     "T6: gated session, cd ../u (ungated) && git push origin main => allow"
assert_contains "$(hook "$N" 'git -C ../g1 push origin main')"     "deny" "T6: non-repo session, git -C ../g1 push origin main => deny"
# The base is the .cwd, not the process folder: relative paths must resolve against the .cwd (process folder deeper).
assert_eq "$(hook "$SP/plain repo" 'cd ../u && git push origin main' "$G1")" "" "T6: relative cd resolves against .cwd, not the process folder => allow"
assert_eq "$(hook "$SP/plain repo" 'git -C ../u push origin main' "$G1")"    "" "T6: relative -C resolves against .cwd, not the process folder => allow"

# 7. The JSON .cwd is the base folder when it is a usable absolute directory.
assert_contains "$(hook "$N" 'git push origin main' "$G1")" "deny" "T7: process in non-repo, .cwd = gated => deny"
assert_eq "$(hook "$G1" 'git push origin main' "$U")"       ""     "T7: process in gated, .cwd = ungated => allow"
assert_contains "$(hook "$G1" 'git push origin main' "relative/dir")" "deny" "T7 control: relative .cwd ignored => process folder (gated) => deny"
assert_contains "$(hook "$G1" 'git push origin main' "$TOP/missing")" "deny" "T7 control: missing .cwd ignored => process folder (gated) => deny"

# 8. Every BAD shape => deny "cannot tell which repo", naming the session folder. Session = a non-repo folder
#    (before v0.5.15 every one of these was ALLOWED from there).
# reason: the deny reason as a caller parses it (the whole output must be one JSON document, nothing else).
reason(){ printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason' 2>/dev/null || echo "(not a JSON deny)"; }
bad(){ local out; out=$(reason "$(hook "$N" "$1")")
  assert_contains "$out" "cannot tell which repo" "T8: $2 => deny, cannot tell which repo"
  assert_contains "$out" 'Run it as `git -C <repo path> push ...` or `cd <repo path> && git push ...` with a plain path.' "T8: $2 => the deny says how to run it"
  assert_contains "$out" "Session folder: $N" "T8: $2 => names the session folder"; }
TAB=$(printf '\t'); NL=$(printf '\nx'); NL=${NL%x}
LONGP=$(printf 'a%.0s' $(seq 1 1100))
bad "cd '$G1' extra && git push origin main"       "cd with two arguments"
bad "cd - && git push origin main"                  "cd -"
bad "cd -P '$G1' && git push origin main"           "cd -P <path>"
bad "pushd '$G1' && git push origin main"           "pushd"
bad "popd && git push origin main"                  "popd"
bad "builtin cd '$G1' && git push origin main"      "builtin cd"
bad 'cd $HOME/x && git push origin main'            "a path holding a dollar sign"
bad 'cd "$X" && git push origin main'               "a double-quoted dollar path"
bad 'cd `pwd` && git push origin main'          "a backtick path"
bad 'cd ~nosuchuser/x && git push origin main'      "~user"
bad "cd 'a${TAB}b' && git push origin main"         "a tab in the path"
bad "cd 'a${NL}b' && git push origin main"          "a newline in the path"
bad "cd $LONGP && git push origin main"             "a path over 1024 characters"
bad "git -C $LONGP push origin main"                "a -C path over 1024 characters"
bad "git --git-dir='$G1/.git' push origin main"     "--git-dir=<path>"
bad "git --git-dir '$G1/.git' push origin main"     "--git-dir <path>"
bad "git --work-tree='$G1' push origin main"        "--work-tree=<path>"
bad "git --work-tree '$G1' push origin main"        "--work-tree <path>"
bad "GIT_DIR='$G1/.git' git push origin main"       "GIT_DIR= prefix"
bad "GIT_WORK_TREE='$G1' git push origin main"      "GIT_WORK_TREE= prefix"
bad "export GIT_DIR='$G1/.git'; git push origin main" "export GIT_DIR= before the push"
bad "cd '$G1' || git push origin main"              "cd followed by ||"
bad "cd '$G1' | git push origin main"               "cd followed by |"
bad "cd '$G1' & git push origin main"               "cd followed by &"
bad "(cd '$G1' && git push origin main)"            "subshell around cd and push"
bad "(cd '$G1') && git push origin main"            "subshell around the cd"
# Controls: a BAD shape AFTER the last push, or with no push at all, changes nothing.
assert_eq "$(hook "$N" "git -C '$G2' push origin feat/x; cd \$X")" "" "T8 control: BAD shape after the last push is ignored => allow"
assert_eq "$(hook "$N" 'cd $X && echo push')"                        "" "T8 control: BAD shape with no push => allow"
assert_eq "$(hook "$N" "cd '$G2'; git push origin feat/x")"          "" "T8 control: cd followed by ; => resolves => allow"
assert_eq "$(hook "$N" "cd '$G2'${NL}git push origin feat/x")"       "" "T8 control: cd followed by newline => resolves => allow"
assert_contains "$(hook "$N" "cd ~/ && git -C '$G1' push origin main")" "deny" "T8 control: cd ~/ expands to HOME, absolute -C wins => deny"
hookh(){ ( cd "$1" && jq -nc --arg c "$2" '{tool_input:{command:$c}}' | HOME="$TOP" SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1 ); }
assert_contains "$(hookh "$N" 'cd ~/g1 && git push origin main')" "No ship-gate pass" "T8 control: cd ~/g1 expands to HOME/g1 (gated) => the usual no-pass deny"
assert_contains "$(hookh "$N" 'cd ~ && git -C g1 push origin main')" "No ship-gate pass" "T8 control: cd ~ then -C g1 => HOME/g1 => the usual no-pass deny"

# 8x. Shapes beyond DESIGN.md section 3 (worker additions, all fail closed). Each one moves the push somewhere the
#     simple cd join would get wrong. The session is gated or ungated so the WRONG answer would be an allow.
badfrom(){ local out; out=$(reason "$(hook "$1" "$2")")
  assert_contains "$out" "cannot tell which repo" "T8x: $3 => deny, cannot tell which repo"; }
badfrom "$G1" "true | cd '$U' && git push origin main"          "cd after a pipe (subshell; the push runs in the gated session)"
badfrom "$G1" "true || cd '$U' && git push origin main"         "cd after || (skipped; the push runs in the gated session)"
badfrom "$G1" "cd '$U' && true & git push origin main"          "a background job between the cd and the push"
badfrom "$U"  "if true; then cd '$G1'; fi; git push origin main" "a cd behind a shell keyword (the push runs in the gated repo)"
badfrom "$U"  "command cd '$G1' && git push origin main"         "command cd"
# The two machine-wide escapes still win over a target deny.
assert_eq "$(cd "$N" && jq -nc --arg c 'cd $X && git push origin main' '{tool_input:{command:$c}}' | SHIPGATE_DISABLE=1 SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1)" "" "T8x: SHIPGATE_DISABLE=1 escapes a cannot-tell deny"
printf '{"enabled":false}' > "$GCFG_TEST"
assert_eq "$(hook "$N" 'cd $X && git push origin main')" "" "T8x: global enabled:false escapes a cannot-tell deny"
assert_eq "$(hook "$N" "git -C '$TOP/missing' push origin main")" "" "T8x: global enabled:false escapes a missing-folder deny"
rm -f "$GCFG_TEST"
assert_contains "$(hook "$N" "git -C '$TOP/missing' push origin main")" "does not exist" "T8x: a push folder that does not exist => deny"
assert_eq "$(hook "$N" "git -C '$G2' push origin feat/x 2>&1 | tail -1")" "" "T8x control: a redirection and a pipe after the push => allow"

# 9. Two pushes to two different repos in one command => deny. Two pushes in ONE repo => fine.
assert_contains "$(hook "$N" "git -C '$G2' push origin feat/x; git -C '$U' push origin main")" "more than one repo" "T9: two pushes, two repos => deny"
assert_contains "$(hook "$N" "git -C '$U' push origin main; git -C '$G1' push origin main")" "more than one repo" "T9: ungated push first, gated push second => deny"
mkdir -p "$G2/sub"
assert_eq "$(hook "$N" "git -C '$G2' push origin feat/x && git -C '$G2/sub' push origin feat/x")" "" "T9 control: two pushes, one repo => allow"

# 10. -C a -C b composes; a quoted path with spaces works.
assert_contains "$(hook "$N" "git -C '$TOP' -C g1 push origin main")"              "No ship-gate pass" "T10: -C <top> -C g1 composes to the gated repo => deny"
assert_contains "$(hook "$N" "git -C \"$SP/gated repo\" push origin main")"        "deny" "T10: -C \"<spaced gated>\" => deny"
assert_eq "$(hook "$G1" "git -C '$SP/plain repo' push origin main")"               ""     "T10: from gated, -C '<spaced ungated>' => allow"
assert_eq "$(hook "$G1" "cd \"$SP\" && git -C 'plain repo' push origin main")"     ""     "T10: cd then relative -C compose => allow"

# 11. The marker is read from the TARGET repo.
G3="$TOP/g3"; mkrepo "$G3" 1; mark "$G3"
assert_eq "$(hook "$N" "git -C '$G3' push origin main")"  "" "T11: non-repo session, valid marker in target => allow"
assert_eq "$(hook "$G1" "git -C '$G3' push origin main")" "" "T11: gated session WITHOUT a marker, valid marker in target => allow"
printf '{"head":"%s","branch":"main","ts":%s,"hotfix":false}' "0000000000000000000000000000000000000000" "$(date +%s)" > "$G3/.git/shipgate/last-pass.json"
assert_contains "$(hook "$N" "git -C '$G3' push origin main")" "different commit" "T11: target marker for another commit => deny"
mark "$G3"; : > "$G1/origin"
assert_eq "$(hook "$G1" "git -C '$G3' push origin main" "$N")" "" "T11: 'origin' as a path is looked up in the push folder, not the process folder => allow"
rm -f "$G1/origin"

# 12. Timing: a 100k-char command full of cd and -C tokens stays O(n).
now_ns(){ local n; n=$(date +%s%N); case "$n" in *N) echo "$(( ${n%N} * 1000000000 ))";; *) echo "$n";; esac; }
PADC=$(printf "cd a && git -C b status; %.0s" $(seq 1 4000))
T_START=$(now_ns); T_OUT=$(hook "$G1" "$PADC git push origin main"); T_END=$(now_ns)
T_MS=$(( (T_END - T_START) / 1000000 )); echo "T12: 100k cd/-C command took ${T_MS}ms"
assert_eq "$([ "$T_MS" -lt 2000 ] && echo ok)" "ok" "T12: 100k-char cd/-C command finishes in <2000ms (got ${T_MS}ms)"
assert_contains "$T_OUT" "too many cd or -C steps" "T12: 100k-char cd/-C command still denies (step cap)"
LONGCD="cd $(printf 'a%.0s' $(seq 1 100000)) && git push origin main"
T_START=$(now_ns); T_OUT=$(hook "$N" "$LONGCD"); T_END=$(now_ns)
T_MS=$(( (T_END - T_START) / 1000000 )); echo "T12: 100k single-path cd took ${T_MS}ms"
assert_eq "$([ "$T_MS" -lt 2000 ] && echo ok)" "ok" "T12: 100k-char cd path finishes in <2000ms (got ${T_MS}ms)"
assert_contains "$T_OUT" "cannot tell which repo" "T12: 100k-char cd path => cannot tell which repo"

# ---- Round 2 (coordinator review of dc583c3): four more fail-opens, each reproduced against that hook. ----
# cannot(): the parsed deny reason holds "cannot tell which repo".
cannot(){ assert_contains "$(reason "$(hook "$1" "$2" "${4:-}")")" "cannot tell which repo" "$3"; }

# 13. A git folder with no work tree (inside .git, or a bare repo) is a repo the gate cannot judge => deny.
#     Only a folder where git rev-parse --git-dir itself fails is "not a repo" => allow.
BR="$TOP/bare.git"; git init -q --bare "$BR"
cannot "$N" "git -C '$G1/.git' push origin main"        "T13: non-repo session, git -C <gated>/.git push => cannot tell"
cannot "$N" "cd '$G1/.git' && git push origin main"     "T13: non-repo session, cd <gated>/.git && git push => cannot tell"
cannot "$N" "git -C '$BR' push origin main"             "T13: non-repo session, git -C <bare repo> push => cannot tell"
cannot "$N" 'git push origin main'                      "T13: .cwd inside <gated>/.git, plain push => cannot tell" "$G1/.git"
assert_eq "$(hook "$G1" "git -C '$N' push origin main")" "" "T13 control: -C a folder that is not a repo => allow"

# 14. A folder that exists but cannot be entered: bash's cd fails (with ; the push runs in the session repo), and git -C
#     fails. The hook must deny instead of reading "not a repo".
D0="$TOP/locked"; mkdir -p "$D0"; chmod 000 "$D0"
assert_contains "$(hook "$G1" "cd '$D0'; git push origin main")"   "cannot enter" "T14: gated session, cd <mode 000>; git push => deny (cannot enter)"
assert_contains "$(hook "$G1" "cd '$D0' && git push origin main")" "cannot enter" "T14: gated session, cd <mode 000> && git push => deny (cannot enter)"
assert_contains "$(hook "$N" "git -C '$D0' push origin main")"     "cannot enter" "T14: git -C <mode 000> push => deny (cannot enter)"
# A failed cd followed by a relative cd: bash stays put, then goes up from the SESSION folder (G1/sub -> G1, gated).
# Reading the text instead (U/locked/.. -> U, ungated) would allow it, so the failed cd itself must deny.
mkdir -p "$G1/sub" "$U/locked"; chmod 000 "$U/locked"
assert_contains "$(hook "$N" "cd '$U/locked'; cd ..; git push origin main" "$G1/sub")" "cannot enter" "T14: failed cd then cd .. => deny at the failed cd (cannot enter)"
chmod 755 "$D0" "$U/locked"

# 15. HOME or CDPATH changed before the push makes cd go somewhere the hook cannot see => BAD.
cannot "$N" "HOME='$G1'; cd && git push origin main"                  "T15: HOME= bare assignment, then bare cd"
cannot "$N" "export HOME='$G1' && cd ~ && git push origin main"       "T15: export HOME=, then cd ~"
cannot "$N" "HOME='$G1' cd && git push origin main"                   "T15: HOME= prefix on the cd itself"
cannot "$N" "declare -x CDPATH='$TOP'; cd g1 && git push origin main"  "T15: declare -x CDPATH="
cannot "$N" "typeset CDPATH='$TOP'; cd g1 && git push origin main"     "T15: typeset CDPATH="
cannot "$N" "local HOME='$G1'; cd && git push origin main"             "T15: local HOME="
cannot "$N" "CDPATH+=:'$TOP'; cd g1 && git push origin main"           "T15: CDPATH+= append"
cannot "$N" "export \"HOME=$G1\" && cd && git push origin main"        "T15: export with a quoted HOME= argument"
assert_eq "$(hook "$N" "git -C '$G2' push origin feat/x; HOME=/x")"    "" "T15 control: HOME= after the last push => allow"
hookc(){ ( cd "$1" && jq -nc --arg c "$2" '{tool_input:{command:$c}}' | CDPATH="$TOP" SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1 ); }
assert_contains "$(reason "$(hookc "$N" 'cd g1 && git push origin main')")" "cannot tell which repo" "T15: CDPATH set in the hook env, relative cd g1 => cannot tell"
assert_contains "$(hookc "$N" 'cd ../g1 && git push origin main')"  "No ship-gate pass" "T15 control: CDPATH set, cd ../g1 is not looked up in CDPATH => usual no-pass deny"
assert_contains "$(hookc "$N" "cd '$G1' && git push origin main")"  "No ship-gate pass" "T15 control: CDPATH set, absolute cd => usual no-pass deny"

# 16. A quoted or escaped cd (or pushd, popd, builtin, command) still runs as that builtin => BAD.
cannot "$U" "\"cd\" '$G1' && git push origin main"        "T16: \"cd\" (double-quoted)"
cannot "$U" "'cd' '$G1' && git push origin main"          "T16: 'cd' (single-quoted)"
cannot "$U" "\\cd '$G1' && git push origin main"          "T16: \\cd (escaped)"
cannot "$U" "c\\d '$G1' && git push origin main"          "T16: c\\d (escaped inside)"
cannot "$U" "\"pushd\" '$G1' && git push origin main"     "T16: \"pushd\""
cannot "$U" "\"command\" cd '$G1' && git push origin main" "T16: \"command\" cd"
cannot "$U" "if true; then \"cd\" '$G1'; fi; git push origin main" "T16: a quoted cd behind a keyword"

# ---- Round 3 (Codex review of ff6e155, reproduced by the coordinator): six more findings. ----
NLc=$(printf '\nx'); NLc=${NLc%x}

# 17. A cd counts only when it surely ran before the push: in the push's own and-or list with only && between them
#     and no || before it, or as the FIRST command of an earlier list. Anything else => BAD.
cannot "$G1" "false && cd '$U'; git push origin main"                         "T17: false && cd <ungated>; git push (bash skips the cd)"
cannot "$G1" "false || true && cd '$U' && git push origin main"               "T17: an || earlier in the cd's list"
cannot "$G1" "true && cd '$U' && git push origin main; git push origin main"  "T17: second push after the && chain ended"
assert_eq "$(hook "$G1" "true && cd '$U' && git push origin main")"            "" "T17 control: same list, only && between => cd counts => allow"
assert_eq "$(hook "$G1" "cd '$U' && true; git push origin main")"              "" "T17 control: cd first in an earlier list => cd counts => allow"
assert_eq "$(hook "$G1" "true && true; cd '$U'; git push origin main")"        "" "T17 control: cd first in a later list (after ;) => cd counts => allow"

# 18. A single & (background) anywhere in a command with a cd before a push => BAD.
cannot "$G1" "cd '$U' && git push origin main & git push origin main"         "T18: backgrounded cd+push, then a push from the session"
assert_eq "$(hook "$N" "git -C '$G2' push origin feat/x &")"                   "" "T18 control: a backgrounded push with no cd => allow"

# 19. An unquoted << (here-document) in a command with any cd or -C => BAD (its body is not commands).
cannot "$G1" "cat <<'EOF'${NLc}cd '$U'${NLc}EOF${NLc}git push origin main"     "T19: here-document body holding a cd"
cannot "$N"  "cat <<EOF${NLc}x${NLc}EOF${NLc}git -C '$G2' push origin feat/x"  "T19: here-document in a command with -C"
assert_eq "$(hook "$G2" "cat <<EOF${NLc}hi${NLc}EOF${NLc}git push origin feat/x")" "" "T19 control: here-document with no cd or -C => allow"

# 20. The dir-mode parser failing => deny (it used to fall back to the session folder).
FA="$TOP/fakeawk"; mkdir -p "$FA"
printf '#!/bin/sh\ncase "$*" in *mode=dir*) exit 2 ;; esac\nexec %s "$@"\n' "$(command -v awk)" > "$FA/awk"; chmod +x "$FA/awk"
OUT20=$(cd "$N" && jq -nc --arg c "git -C '$G1' push origin main" '{tool_input:{command:$c}}' | PATH="$FA:$PATH" SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1)
assert_contains "$(reason "$OUT20")" "cannot tell which repo" "T20: dir-mode awk exits 2 => deny (non-repo session, gated target)"

# 21. Size: about 2 MB of -C pairs must stay well under the 15 s hook timeout (a timeout ALLOWS the push).
NP=$(( 2000000 / ( ${#G1} + 4 ) ))
BIGC="git $(printf -- "-C $G1 %.0s" $(seq 1 "$NP"))push origin main"
echo "T21: command is ${#BIGC} bytes ($NP -C pairs)"
T_START=$(now_ns); OUT21=$(cd "$N" && printf '%s' "$BIGC" | jq -Rsc '{tool_input:{command:.}}' | SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1); T_END=$(now_ns)
T_MS=$(( (T_END - T_START) / 1000000 )); echo "T21: 2 MB -C command took ${T_MS}ms"
assert_eq "$([ "$T_MS" -lt 3000 ] && echo ok)" "ok" "T21: 2 MB -C command finishes in <3000ms (got ${T_MS}ms)"
assert_contains "$(reason "$OUT21")" "too long" "T21: 2 MB -C command => cannot tell (too long to read in time)"
# 21b. Under the size gate, the 64-step cap is enforced WHILE the -C values are read: the deny names the 65th -C path
#      (a cap applied only at the end names none, after building the whole list).
NPB=$(( 190000 / ( ${#G1} + 4 ) ))
MIDC="git $(printf -- "-C $G1 %.0s" $(seq 1 "$NPB"))push origin main"
T_START=$(now_ns); OUT21b=$(cd "$N" && printf '%s' "$MIDC" | jq -Rsc '{tool_input:{command:.}}' | SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP" 2>&1); T_END=$(now_ns)
T_MS=$(( (T_END - T_START) / 1000000 )); echo "T21b: ${#MIDC}-byte -C command took ${T_MS}ms"
assert_contains "$(reason "$OUT21b")" "too many cd or -C steps" "T21b: 190 KB of -C pairs => cannot tell (step cap)"
assert_contains "$(reason "$OUT21b")" "Target given: $G1" "T21b: the cap fires while reading -C values (names the 65th path)"
assert_eq "$([ "$T_MS" -lt 2000 ] && echo ok)" "ok" "T21b: 190 KB -C command finishes in <2000ms (got ${T_MS}ms)"

# 21c. The cap counts pushes too: 70 plain pushes in one command => BAD at the 65th step.
MANYP=$(printf 'git push origin feat/x; %.0s' $(seq 1 70))
assert_contains "$(reason "$(hook "$G2" "$MANYP")")" "too many cd or -C steps" "T21c: 70 pushes in one command => cannot tell (step cap)"

# 22. HOME/CDPATH text with no cd and no -C must not change anything (it used to deny).
assert_eq "$(hook "$G2" "printf '%s\n' HOME=example && git push origin feat/x")" "" "T22: printf HOME=example && git push origin feat/x => allow"
assert_eq "$(hook "$G2" "CDPATH=/x; git push origin feat/x")"                    "" "T22: CDPATH= with no cd and no -C => allow"
cannot "$N" "HOME='$G1'; git -C ~ push origin main"                              "T22: HOME= then a -C path starting with ~ => cannot tell"

# 23. A newline right after &&, || or | continues the same list in bash (round 4). The cd after it is conditional.
cannot "$G1" "false &&${NLc}cd '$U'${NLc}git push origin main"   "T23: false && NL cd <ungated> NL git push"
cannot "$G1" "true ||${NLc}cd '$U'${NLc}git push origin main"    "T23: true || NL cd <ungated> NL git push"
cannot "$G1" "echo x |${NLc}cd '$U'${NLc}git push origin main"   "T23: echo x | NL cd <ungated> NL git push"
assert_eq "$(hook "$G1" "cd '$U' &&${NLc}git push origin main")"            "" "T23 control: cd <ungated> && NL git push => judged in the cd folder => allow"
assert_eq "$(hook "$G1" "true &&${NLc}cd '$U' &&${NLc}git push origin main")" "" "T23 control: true && NL cd && NL git push => allow"

# ---- Round 5 (Codex round 2): comments, here-strings, a later background job, size-gate parity. ----
# 24. An unquoted # that starts a word is a comment in bash: it adds no words, up to the newline.
cannot "$G1" "false && # note${NLc}cd '$U'${NLc}git push origin main"   "T24: false && # comment NL cd <ungated> NL git push"
assert_contains "$(hook "$G1" "# setup; cd '$U'${NLc}git push origin main")" "No ship-gate pass" "T24: a cd inside a comment is not run => judged in the session (gated) => usual no-pass deny"
assert_eq "$(hook "$G2" "cd . # stay${NLc}git push origin feat/x")"   "" "T24: cd . # comment NL git push origin feat/x => allow"

# 25. A here-string (<<<) is not a here-document. A background & matters only before the push or ending its list.
assert_eq "$(hook "$G2" "cat <<< ready && cd . && git push origin feat/x")" "" "T25: here-string with a cd => allow"
assert_eq "$(hook "$G2" "cd . && git push origin feat/x; sleep 1 &")"      "" "T25: a background job AFTER the push list => allow"
cannot "$G1" "cd '$U' && git push origin main &"                            "T25: a background & ending the push list => cannot tell"

# 26. The early 200 KB gate applies only to a command with a cd word or -C text. Otherwise main's behaviour.
XS=$(head -c 201000 < /dev/zero | tr '\0' 'x')
assert_eq "$(hook "$G2" "printf '%s' '$XS' && git push origin feat/x")"     "" "T26: 201 KB printf && git push origin feat/x (no cd, no -C) => allow (as on main)"
assert_contains "$(hook "$G1" "printf '%s' '$XS' && git push origin main")" "No ship-gate pass" "T26 control: the same to protected main, no pass => the usual no-pass deny (as on main)"
assert_contains "$(reason "$(hook "$N" "git -C '$G1' push origin main && echo $XS")")" "too long" "T26 control: 201 KB with -C => early too-long deny"

# 27. The early size gate must see a cd after a separator (round 6: the bracket glob never matched one).
XP=$(head -c 210000 < /dev/zero | tr '\0' 'x')
for _sep in ' && ' ';' '|'; do
  T_START=$(now_ns); OUT27=$(hook "$N" "true $XP${_sep}cd '$G1' && git push origin main"); T_END=$(now_ns)
  T_MS=$(( (T_END - T_START) / 1000000 )); echo "T27: 210 KB padded cd after '${_sep}' took ${T_MS}ms"
  assert_contains "$(reason "$OUT27")" "too long to read in time" "T27: 210 KB padding then '${_sep}cd <repo>' => early size-gate deny"
  assert_eq "$([ "$T_MS" -lt 2000 ] && echo ok)" "ok" "T27: 210 KB padded cd after '${_sep}' finishes in <2000ms (got ${T_MS}ms)"
done

rm -rf "$TOP"
assert_summary
