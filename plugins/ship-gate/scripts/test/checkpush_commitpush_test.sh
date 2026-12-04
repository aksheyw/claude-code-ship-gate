#!/usr/bin/env bash
# v0.5.10: (1) a command that moves the protected branch (commit, merge, pull, ...) and THEN pushes must be denied:
# the hook reads the branch tip BEFORE the command runs, so a valid pass for the old tip would carry the new,
# unchecked commit (Codex #2, 2026-12-04, reproduced). (2) Every block says what it saw, why, and the next step.
# Every case holds a VALID marker for the current tip, so a deny can only come from the new checks.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; CP="$DIR/../check-push.sh"
GCFG_TEST="$(mktemp -u)"
runj(){ local o rc=0; o=$(printf '%s' "$1" | jq -Rsc '{tool_input:{command: .}}' | SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST" bash "$CP") || rc=$?; printf '%s' "$o"; [ "$rc" = 0 ] || printf '[exit %s]' "$rc"; }
reason(){ runj "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null || true; }
mark(){ mkdir -p .git/shipgate; printf '{"head":"%s","branch":"main","ts":%s,"hotfix":false}' "$(git rev-parse "${1:-main}")" "${2:-$(date +%s)}" > .git/shipgate/last-pass.json; }
newrepo(){ local r; r=$(mktemp -d); cd "$r"; git init -q; git commit -q --allow-empty -m init; git branch -M main; printf '{"mainBranch":"main"}' > .shipgate.json; }
B1=$(mktemp -d); git init -q --bare "$B1"

newrepo; git remote add origin "$B1"; mark
# --- (1) branch-moving command before the push: deny ---
assert_contains "$(runj 'git commit -m x && git push origin main')" "deny" "C1: commit && push => deny"
assert_contains "$(runj 'git commit -am "fix it"; git push')" "deny" "C2: commit; bare push => deny"
assert_contains "$(runj 'git merge feature && git push origin main')" "deny" "C3: merge && push => deny"
assert_contains "$(runj 'git pull && git push origin main')" "deny" "C4: pull && push => deny"
assert_contains "$(runj 'git pull --rebase origin main && git push origin main')" "deny" "C4b: pull --rebase && push => deny"
assert_contains "$(runj 'git rebase main && git push origin main')" "deny" "C5: rebase && push => deny"
assert_contains "$(runj 'git cherry-pick abc123 && git push origin main')" "deny" "C6: cherry-pick && push => deny"
assert_contains "$(runj 'git -C . commit -m x && git push origin main')" "deny" "C7: git -C . commit && push => deny"
assert_contains "$(runj 'git reset --hard HEAD~1 && git push origin main')" "deny" "C8: reset && push => deny"
assert_contains "$(runj 'git am fix.patch && git push origin main')" "deny" "C9: am && push => deny"
assert_contains "$(runj 'git revert --no-edit HEAD && git push origin main')" "deny" "C10: revert && push => deny"
assert_contains "$(runj 'git commit --amend --no-edit && git push origin main')" "deny" "C11: commit --amend && push => deny"
assert_contains "$(runj 'git update-ref refs/heads/main HEAD && git push origin main')" "deny" "C12: update-ref && push => deny"
assert_contains "$(runj 'git branch -f main HEAD && git push origin main')" "deny" "C13: branch -f && push => deny"
assert_contains "$(runj 'git branch -M feature main && git push origin main')" "deny" "C13b: branch -M (rename onto main) && push => deny"
assert_contains "$(runj 'git commit -m x
git push origin main')" "deny" "C14: commit, newline, push => deny"
# (A push after "then" is not seen as a push at all by the locked parser: README scope, simple commands only.)
assert_contains "$(runj 'git commit -m x || exit 1; git push origin main')" "deny" "C15: commit || exit; push => deny"
assert_contains "$(runj 'git commit -m x && git push origin main 2>&1')" "deny" "C16: with a redirection => deny"
# --- harmless git commands before the push, or a commit after it: allow ---
assert_contains "$(runj 'git push origin main && git commit -m x')" "deny" "C20: push first, commit after: counted anywhere (a loop or a later push can reorder) => deny"
assert_eq "$(runj 'git status && git push origin main')" "" "C21: status && push => allow"
assert_eq "$(runj 'git log --oneline -3 && git push origin main')" "" "C22: log && push => allow"
assert_contains "$(runj 'git fetch && git push origin main')" "deny" "C23: fetch can move main through a configured refspec => deny"
assert_eq "$(runj 'git add . && git push origin main')" "" "C24: add && push => allow"
assert_eq "$(runj 'git merge-base main HEAD && git push origin main')" "" "C25: merge-base is not merge => allow"
assert_eq "$(runj 'git branch --show-current && git push origin main')" "" "C26: branch --show-current => allow"
assert_contains "$(runj 'git branch -d old && git push origin main')" "deny" "C27: branch with arguments counts as a possible move (cheap: run it alone, then push alone) => deny"
assert_eq "$(runj 'echo git commit -m x && git push origin main')" "" "C28: git commit only as an echo argument => allow"
assert_eq "$(runj 'git commit -m "x" --dry-run 2>/dev/null; echo ok')" "" "C29: commit with no push in the command => allow"
assert_eq "$(runj 'git push origin main # git commit later')" "" "C30: commit only inside a comment => allow"
assert_contains "$(runj 'git stash && git push origin main')" "deny" "C31: stash branch can move HEAD => deny"
assert_contains "$(runj 'git checkout main && git push origin main')" "deny" "C32: checkout is not on the read-only list (checkout -B moves a branch) => deny"
git checkout -q main
assert_eq "$(runj 'git push origin main')" "" "C32b: the recovery path: after running the checkout alone, the push alone goes through on the same pass"
# Review findings, 2026-12-04 (Codex, agy, automated security review): each of these got through cae1c14.
assert_contains "$(runj 'git push origin main && git commit -m x && git push origin main')" "deny" "C17: push, commit, push => deny"
assert_contains "$(runj 'git push --dry-run origin main && git commit -m x && git push origin main')" "deny" "C18: dry-run push, commit, push => deny"
assert_contains "$(runj 'git checkout -B main HEAD && git push origin main')" "deny" "C19: checkout -B => deny"
assert_contains "$(runj 'git switch -C main HEAD && git push origin main')" "deny" "C19b: switch -C => deny"
assert_contains "$(runj 'git branch --forc main HEAD && git push origin main')" "deny" "C19c: an abbreviated --force => deny"
assert_contains "$(runj 'git ci -m x && git push origin main')" "deny" "C19d: an alias (unknown subcommand) => deny"
assert_contains "$(runj 'git fetch origin main:main && git push origin main')" "deny" "C19e: fetch with a refspec can move main => deny"
assert_contains "$(runj 'git worktree add -B main ../x && git push origin main')" "deny" "C19f: worktree add -B => deny"
assert_contains "$(runj 'git tag v1 && git push origin main')" "deny" "C33: tag can move a refspec source => deny"
git tag release main; git checkout -q -b side; git commit -q --allow-empty -m side
assert_contains "$(runj 'git tag -f release HEAD && git push origin release:main')" "deny" "C19g: tag -f moves the pushed source => deny"
git checkout -q main
# (A push after "do" or "then" is not seen as a push by the locked parser at all: recorded for the owner.)
assert_contains "$(runj 'git push origin main; while false; do git commit -m x; done')" "deny" "C38: a commit inside a loop in the same command => deny"
assert_contains "$(runj 'git push origin main $(git commit -m x)')" "deny" "C39: a commit inside \$(...) runs before the push => deny"
assert_eq "$(runj 'git push origin main && git push origin main')" "" "C37: two pushes with nothing between => allow"
assert_eq "$(runj 'git branch -a && git push origin main')" "" "C34: branch -a only lists => allow"
assert_eq "$(runj 'git branch && git push origin main')" "" "C35: bare branch only lists => allow"
assert_eq "$(runj 'git -C . status && git push origin main')" "" "C36: global options before a read-only subcommand => allow"
# A command over 200,000 BYTES is denied even when it is fewer characters (UTF-8).
U8=$(printf 'git tag -a v1 -m "%s" && git push origin main' "$(head -c 110000 < /dev/zero | tr '\0' 'x' | sed 's/x/é/g')")
assert_contains "$(LC_ALL=en_US.UTF-8 runj "$U8")" "too long" "U1: 110,000 two-byte characters (220 KB) => deny as too long"

# The reason names the command and gives a next step the agent can act on.
RS=$(reason 'git commit -m x && git push origin main')
assert_contains "$RS" "git commit" "C40: the reason names the branch-moving command"
assert_contains "$RS" "$(git rev-parse --short main)" "C40b: the reason names the commit the pass covers"
assert_contains "$RS" "Next step:" "C40c: the reason gives a next step"
assert_contains "$RS" "/shipgate" "C40d: the next step is to re-run /shipgate"

# A repo with no origin but another remote skips the destination check (v0.5.9); the commit check must still run.
newrepo; git remote add github "$B1"; mark
assert_contains "$(runj 'git commit -m x && git push github main')" "deny" "C50: no origin, other remote: commit && push => deny"
assert_eq "$(runj 'git push github main')" "" "C50b: control: the push alone => allow"
# No remotes at all.
newrepo; mark
assert_contains "$(runj 'git commit -m x && git push origin main')" "deny" "C51: no remotes: commit && push => deny"

# --- (2) every block says what, why and the next step ---
newrepo; git remote add origin "$B1"; mark
git commit -q --allow-empty -m one; git commit -q --allow-empty -m two
RS=$(reason 'git push origin main')
assert_contains "$RS" "different commit" "M1: a moved tip is still reported as a different commit"
assert_contains "$RS" "were added" "M1b: it says new commits came after the pass"
assert_contains "$RS" "Next step:" "M1c: it gives a next step"
mark; git reset -q --hard HEAD~2; git commit -q --allow-empty -m rewritten
RS=$(reason 'git push origin main')
assert_contains "$RS" "rewritten" "M2: a tip that does not descend from the pass says the branch was rewritten"
assert_contains "$RS" "Next step:" "M2b: it gives a next step"
mark main 1000
RS=$(reason 'git push origin main')
assert_contains "$RS" "expired" "M3: an old pass still says expired"
assert_contains "$RS" "Next step:" "M3b: it gives a next step"
rm -f .git/shipgate/last-pass.json
RS=$(reason 'git push origin main')
assert_contains "$RS" "No ship-gate pass" "M4: no pass still says so"
assert_contains "$RS" "Next step:" "M4b: it gives a next step"
printf '{"head":"","branch":"main","ts":1}' > .git/shipgate/last-pass.json
RS=$(reason 'git push origin main')
assert_contains "$RS" "corrupt" "M5: an empty head still says corrupt"
assert_contains "$RS" "Next step:" "M5b: it gives a next step"
mark; git remote add upstream "$B1"
RS=$(reason 'git push upstream main')
assert_contains "$RS" "not origin" "M6: another remote still says not origin"
assert_contains "$RS" "Next step:" "M6b: it gives a next step"
printf '{"head":"%s","branch":"dev","ts":%s,"hotfix":false}' "$(git rev-parse main)" "$(date +%s)" > .git/shipgate/last-pass.json
RS=$(reason 'git push origin main')
assert_contains "$RS" "Next step:" "M7: a pass for another branch gives a next step"
mark
RS=$(reason 'git push origin nosuchref:main')
assert_contains "$RS" "Next step:" "M8: an unknown refspec source gives a next step"
RS=$(reason 'git push origin :main')
assert_contains "$RS" "Next step:" "M9: a branch deletion gives a next step"
printf '{"head":"-h","branch":"main","ts":%s,"hotfix":false}' "$(date +%s)" > .git/shipgate/last-pass.json
RS=$(reason 'git push origin main')
assert_contains "$RS" "different commit" "M10: a marker head that is not a commit id still denies"
has(){ case "$1" in *"$2"*) echo y ;; *) echo n ;; esac; }
assert_eq "$(has "$RS" rewritten)$(has "$RS" "were added")" "nn" "M10b: a head that is not a commit id is never handed to git"
git commit -q --allow-empty -m a1; git commit -q --allow-empty -m a2; mark
RS=$(reason 'git push origin HEAD~2:main')
assert_contains "$RS" "older commit" "M12: pushing an ancestor of the checked commit says older commit"
# The reason check is bounded: more than 1000 new commits are not counted (an unbounded walk could time out = allow).
mark
{ printf 'commit refs/heads/main\ncommitter t <t@t> 1 +0000\ndata 1\nx\nfrom refs/heads/main^0\n\n'; i=1; while [ $i -lt 1005 ]; do printf 'commit refs/heads/main\ncommitter t <t@t> 1 +0000\ndata 1\nx\n\n'; i=$((i+1)); done; } | git fast-import --quiet --force
RS=$(reason 'git push origin main')
assert_contains "$RS" "more than 1000" "M11: 1005 new commits are reported as more than 1000, not counted"
assert_contains "$RS" "Next step:" "M11b: it gives a next step"
assert_summary
