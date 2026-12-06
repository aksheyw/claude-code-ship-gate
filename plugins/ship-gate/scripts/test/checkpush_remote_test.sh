#!/usr/bin/env bash
# v0.5.9 (Hole A): the pre-marker secret scan measures only what ORIGIN lacks (secret-scan.sh R=origin). A pass marker
# must therefore not let a protected push go to any OTHER destination: another remote, a URL, or a path. Every case
# below holds a VALID marker, so a deny can only come from the destination check.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; CP="$DIR/../check-push.sh"
GCFG_TEST="$(mktemp -u)"
# The hook's exit code is part of the answer: only 0 with no output is an allow. A crash (any other code) must not
# read as an allow, so a non-zero exit is appended to the output and an allow assert then fails (Codex, 2026-12-04).
runj(){ local o rc=0; o=$(printf '%s' "$1" | jq -Rsc '{tool_input:{command: .}}' | SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP") || rc=$?; printf '%s' "$o"; [ "$rc" = 0 ] || printf '[exit %s]' "$rc"; }
mark(){ mkdir -p .git/shipgate; printf '{"head":"%s","branch":"main","ts":%s,"hotfix":false}' "$(git rev-parse main)" "$(date +%s)" > .git/shipgate/last-pass.json; }
newrepo(){ local r; r=$(mktemp -d); cd "$r"; git init -q; git commit -q --allow-empty -m init; git branch -M main; printf '{"mainBranch":"main"}' > .shipgate.json; }
B1=$(mktemp -d); git init -q --bare "$B1"; B2=$(mktemp -d); git init -q --bare "$B2"

newrepo; R=$PWD; git remote add origin "$B1"; git remote add upstream "$B2"; mark
assert_eq "$(runj 'git push origin main')" "" "R1: push origin main with a valid marker => allow"
assert_eq "$(runj 'git push -u origin main')" "" "R9: -u origin main => allow"
assert_eq "$(runj 'git push --force-with-lease origin main')" "" "R15: option before origin => allow"
assert_eq "$(runj 'git push -o ci.skip origin main')" "" "R16: -o takes a value; the remote is still origin => allow"
assert_eq "$(runj 'git push --push-option=x origin HEAD:main')" "" "R17: --push-option=x origin HEAD:main => allow"
assert_eq "$(runj 'git push origin')" "" "R19: push origin (no refspec) while on main => allow"
assert_eq "$(runj "git -C $R push origin main")" "" "R13: git -C <repo> push origin main => allow"
assert_eq "$(runj 'git push "origin" main')" "" "R1b: a quoted origin => allow"
assert_eq "$(runj 'git push')" "" "R18: bare push, no upstream set, git defaults to origin => allow"
OUT=$(runj 'git push upstream main')
assert_contains "$OUT" "deny" "R2: push to another remote => deny"
assert_contains "$OUT" "origin" "R2: the reason names origin"
assert_contains "$(runj 'git push https://example.invalid/x.git main')" "deny" "R3: push to a URL => deny"
assert_contains "$(runj 'git push git@example.invalid:x.git main')" "deny" "R4: push to an scp-style URL => deny"
assert_contains "$(runj "git push $B2 main")" "deny" "R14: push to a path => deny"
assert_contains "$(runj 'git push origin main && git push upstream main')" "deny" "R10: a second push in the same command to another remote => deny"
assert_contains "$(runj 'git push --repo=upstream')" "deny" "R11: --repo=upstream => deny"
assert_contains "$(runj 'git push --repo upstream')" "deny" "R11b: --repo upstream => deny"
assert_contains "$(runj "git push 'upstream' main")" "deny" "R2b: a quoted remote name => deny"
git config branch.main.remote origin
assert_eq "$(runj 'git push')" "" "R5: bare push, branch remote origin => allow"
git config branch.main.remote upstream
assert_contains "$(runj 'git push')" "deny" "R6: bare push, branch remote upstream => deny"
git config branch.main.remote origin; git config branch.main.pushRemote upstream
assert_contains "$(runj 'git push')" "deny" "R7: bare push, branch pushRemote upstream => deny"
git config --unset branch.main.pushRemote; git config remote.pushDefault upstream
assert_contains "$(runj 'git push')" "deny" "R8: bare push, remote.pushDefault upstream => deny"
assert_contains "$(runj 'git push -u')" "deny" "R8b: bare push with only options => deny"
git config --unset remote.pushDefault
assert_eq "$(runj 'git push')" "" "R8c: config restored => allow (control)"

# No origin, but another remote: the scan covered everything reachable (no origin to exclude), so any remote is fine.
newrepo; git remote add github "$B1"; mark
assert_eq "$(runj 'git push github main')" "" "R12: no origin remote; the scan was full => allow"
# No remotes at all: the scan read no commits, so a push to a URL would send commits nobody scanned.
newrepo; mark
assert_contains "$(runj 'git push https://example.invalid/x.git main')" "deny" "R21: no remotes at all, push to a URL => deny"
assert_eq "$(runj 'git push origin main')" "" "R21b: no remotes, push origin main => allow (git itself refuses: origin is not a remote)"
newrepo; git remote add origin "$B1"; git remote add upstream "$B2"; mark
assert_contains "$(runj 'git push --repo=origin upstream main')" "deny" "R23: --repo with a positional remote (git lets the positional win) => deny"
assert_contains "$(runj 'git -c remote.origin.pushurl=/tmp/x push origin main')" "deny" "R24: git -c on the push can repoint origin => deny"
assert_contains "$(runj 'git -cremote.origin.url=/tmp/x push origin main')" "deny" "R24b: glued -c form => deny"
assert_eq "$(runj 'git -C . push origin main')" "" "R24c: -C is not -c => allow"
# R25: a long command must finish well inside the hook timeout (15 s). Bash substitutions took 23 s at 8 KB.
LONG="git push origin main && echo $(head -c 150000 < /dev/zero | tr '\0' ';')"
T0=$(date +%s); OUT25=$(runj "$LONG"); T1=$(date +%s)
assert_eq "$([ $((T1 - T0)) -le 5 ] && echo fast || echo slow)" "fast" "R25: a 150 KB command is checked in under 5 s"
assert_eq "$OUT25" "" "R25: ...and still allowed (it only pushes to origin)"
LONG2="git push upstream main && echo $(head -c 150000 < /dev/zero | tr '\0' ';')"
assert_contains "$(runj "$LONG2")" "deny" "R25b: a 150 KB command to another remote => deny"
LONG3="git log --grep \"$(head -c 150000 < /dev/zero | tr '\0' 'x')\" && git push origin main"
T0=$(date +%s); OUT25c=$(runj "$LONG3"); T1=$(date +%s)
assert_eq "$([ $((T1 - T0)) -le 5 ] && echo fast || echo slow)" "fast" "R25c: a 150 KB quoted message is checked in under 5 s"
assert_eq "$OUT25c" "" "R25c: ...and the push to origin is allowed"
assert_contains "$(runj 'git push N main')" "deny" "R26: a remote word equal to the internal no-destination line => deny"
assert_contains "$(runj 'git push @DEFAULT@ main')" "deny" "R26b: the old sentinel word => deny"
assert_contains "$(runj 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.url GIT_CONFIG_VALUE_0=/tmp/x git push origin main')" "deny" "R28: GIT_CONFIG_ env before git => deny"
assert_eq "$(runj 'FOO=1 git push origin main')" "" "R28b: an unrelated env assignment => allow"
assert_contains "$(runj "$(printf 'git push origin main; gi\\\nt push upstream main')")" "deny" "R29: a second push split by a line continuation => deny"
assert_contains "$(runj 'git push origin main && `git push upstream main`')" "deny" "R30: a second push inside backticks => deny"
newrepo; mkdir origin; mark
assert_contains "$(runj 'git push origin main')" "deny" "R27: no remotes, but ./origin is a folder git would push to => deny"
newrepo; git config url."$B1".insteadOf origin; mark
assert_contains "$(runj 'git push origin main')" "deny" "R27b: no remotes, but url.*.insteadOf rewrites origin => deny"
newrepo; git remote add origin "$B1"; git remote add upstream "$B2"; mark
# Quotes are honored: these are normal pushes to origin and must not be blocked (agy review, 2026-12-04).
# v0.5.15: the push is now judged in the -C folder, and a folder that does not exist is denied. So the spaced and
# parenthesised paths are real links to this repo (they were made-up /tmp paths, judged against the session repo).
QP=$(mktemp -d); mkdir -p "$QP/My Projects"; ln -s "$PWD" "$QP/My Projects/repo"; ln -s "$PWD" "$QP/repo (1)"
assert_eq "$(runj "git -C \"$QP/My Projects/repo\" push origin main")" "" "R31: -C with a quoted path containing spaces => allow"
assert_eq "$(runj "git -C \"$QP/repo (1)\" push origin main")" "" "R32: -C with a quoted path containing parentheses => allow"
# v0.5.10: these use git log --grep (read-only), not git commit or git tag: another git command that can move a ref in the
# same command as the push is now denied (checkpush_commitpush_test.sh). The quoting under test is the same.
assert_eq "$(runj 'git log --grep "docs: explain git push workflow" && git push origin main')" "" "R33: 'git push' inside a quoted message => allow"
assert_eq "$(runj "git log --grep 'x; git push upstream main' && git push origin main")" "" "R35: a quoted ; git push upstream inside a message => allow"
git config remote.pushDefault upstream
assert_eq "$(runj 'git push -o "k=a;b" origin main')" "" "R34: a quoted ; inside an -o value => allow"
git config --unset remote.pushDefault
assert_contains "$(runj 'git push "up"stream main')" "deny" "R36: a remote name split across quotes => deny"
# Rare but valid pushes to origin (Codex, 2026-12-04): none of these may be blocked.
assert_eq "$(runj 'git push --recurse-submodules on-demand origin main')" "" "R38: --recurse-submodules takes a value => allow"
assert_eq "$(runj 'git push -uo ci.skip origin main')" "" "R39: bundled -uo takes a value => allow"
assert_eq "$(runj 'git push origin main # later; git push upstream main')" "" "R40: a shell comment (even with a ; in it) is not a second push => allow"
C41=$(printf 'git log --grep $\047it\\\047s ready\047 && git push origin main')   # an ANSI-C quoted message
assert_eq "$(runj "$C41")" "" "R41: an ANSI-C quoted message => allow"
assert_contains "$(runj 'git push origin main
git push upstream main')" "deny" "R40b: a second push on the next line => deny"
assert_contains "$(runj 'git push origin main # x
git push upstream main')" "deny" "R40c: a comment ends at the newline; the push after it is read => deny"
# Over 200 KB the command is denied outright rather than risk the hook timing out (a timeout ALLOWS the push).
HUGE="git push origin main && echo $(head -c 210000 < /dev/zero | tr '\0' 'x')"
assert_contains "$(runj "$HUGE")" "too long" "R42: a push command over 200 KB => deny (too long to check)"
# Third review round (agy, 2026-12-04): normal commands that must not be blocked, and env that must be.
assert_eq "$(runj 'GIT_TERMINAL_PROMPT=0 git push origin main')" "" "R44: GIT_TERMINAL_PROMPT=0 before git => allow"
assert_eq "$(runj 'GIT_SSH_COMMAND="ssh -i ~/.ssh/k" git push origin main')" "" "R45: GIT_SSH_COMMAND before git => allow"
assert_contains "$(runj 'GIT_CONFIG_KEY_0=remote.origin.url git push origin main')" "deny" "R46: GIT_CONFIG_KEY_0 (with a digit) => deny"
assert_contains "$(runj 'HOME=/tmp/h git push origin main')" "deny" "R47: HOME= before git can swap the global config => deny"
assert_eq "$(runj 'git push 2>/dev/null origin main')" "" "R48: a redirection before the remote => allow"
assert_eq "$(runj 'git push origin>/dev/null main')" "" "R49: a redirection glued to the remote => allow"
assert_eq "$(runj 'git push origin main 2>&1 | tail -3')" "" "R50: 2>&1 and a pipe after the push => allow"
assert_eq "$(runj 'echo run git push to deploy && git push origin main')" "" "R51: 'git push' as words in an echo => allow"
assert_contains "$(runj 'FOO=1 git push upstream main')" "deny" "R52: an unrelated assignment, push to another remote => deny"
assert_contains "$(runj 'ls; git push upstream main')" "deny" "R53: a push after another command => deny"
assert_eq "$(runj 'git push > /tmp/log origin main')" "" "R55: a spaced redirection's target is not the destination => allow"
assert_contains "$(runj 'git push > /tmp/log upstream main')" "deny" "R54: a spaced redirection is skipped, the real remote is still read => deny"
# Fourth round (automated, 2026-12-04).
assert_contains "$(runj 'git push >&2 upstream main')" "deny" "R56: >&2 is one redirection; the remote after it is still read => deny"
assert_eq "$(runj 'git push origin main >&2')" "" "R56b: >&2 after the push => allow"
assert_eq "$(runj 'git push origin main &>/dev/null')" "" "R56c: &> redirection => allow"
assert_contains "$(runj 'git push origin2>/dev/null main')" "deny" "R57: origin2>x names the remote origin2, not origin => deny"
assert_contains "$(runj "$(printf 'git push origin main # note \\\ngit push upstream main')")" "deny" "R58: a comment ending in a backslash still ends at the newline => deny"
# Codex round 3 (2026-12-04).
assert_contains "$(runj 'git push 2>&1 upstream main')" "deny" "R59: 2>&1 before the remote; the remote is still read => deny"
assert_contains "$(runj 'git push origin main && if git push upstream main; then :; fi')" "deny" "R60: a second push inside if => deny"
assert_contains "$(runj 'git push -ohello upstream main')" "deny" "R61: -ohello carries its value; upstream is the remote => deny"
assert_eq "$(runj 'git push -ohello origin main')" "" "R61b: -ohello origin main => allow"
assert_eq "$(runj 'git push -uo ci.skip origin main')" "" "R61c: -uo still takes the next word => allow"
# Codex round 4 + automated round 5 (2026-12-04).
assert_contains "$(runj 'git push origin main; echo done\>& git push upstream main')" "deny" "R62: an escaped > does not make the next & a redirection => deny"
assert_eq "$(runj 'git push &>/dev/null origin main')" "" "R63: &>/dev/null before the remote => allow"
assert_eq "$(runj 'git push &> /dev/null origin main')" "" "R63b: &> /dev/null (spaced) before the remote => allow"
assert_eq "$(runj 'git push --push-option 2>&1 ci.skip origin main')" "" "R64: a redirection between an option and its value => allow"
assert_contains "$(runj 'git push origin main; >/dev/null git push upstream main')" "deny" "R65: a redirection before git still leaves git in command position => deny"
assert_contains "$(runj 'git push origin main; 2> /tmp/e git push upstream main')" "deny" "R65b: a spaced redirection before git => deny"
mkdir origin
assert_eq "$(runj 'git push origin main')" "" "R37: a folder named origin does not matter when origin IS a remote => allow"
rmdir origin
assert_summary