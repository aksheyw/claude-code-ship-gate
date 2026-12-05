#!/usr/bin/env bash
# v0.5.13 (wish-list N8): instruction files (CLAUDE.md, AGENTS.md, skills, agent and rule files) count as code for the
# judgment gates even though they end in .md. Plain docs keep the docs-only shortcut.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; SG="$DIR/../ship-gate.sh"
GCFG_TEST="$(mktemp -u)"; export SHIPGATE_GLOBAL_CONFIG="$GCFG_TEST"
ROOT=$(mktemp -d); N=0
mk(){ N=$((N+1)); W="$ROOT/r$N/work"; UP="$ROOT/r$N/up.git"; mkdir -p "$W"
  git init -q -b main "$W"; git init -q --bare "$UP"; git -C "$W" config user.email t@t; git -C "$W" config user.name t
  DEF='{"mainBranch":"main"}'; printf '%s\n' "${1:-$DEF}" > "$W/.shipgate.json"; jq empty "$W/.shipgate.json"; echo base > "$W/base.txt"
  git -C "$W" add -A; git -C "$W" commit -q -m base; git -C "$W" remote add origin "$UP"; git -C "$W" push -q origin main; }
put(){ mkdir -p "$(dirname "$W/$1")"; printf '%s\n' "$2" > "$W/$1"; }
code(){ put "$1" "$2"; git -C "$W" add -A; git -C "$W" commit -q -m "change $1"; }
wm(){ RC=0; OUT=$(bash "$SG" write-marker "$W" false 2>&1) || RC=$?; }
rr(){ ( cd "$W" && bash "$SG" review-receipt . codeReview Approve && bash "$SG" review-receipt . security Approve ) >/dev/null 2>&1; }
do_(){ RC3=0; OUT3=$(bash "$SG" docs-only "$W" 2>&1) || RC3=$?; }
refused(){ case "$RC" in 4) echo refused ;; 0) echo written ;; *) echo "exit $RC" ;; esac; }

# 1. A push that sends an instruction file is not docs-only.
for f in CLAUDE.md AGENTS.md sub/dir/CLAUDE.md skills/x/SKILL.md skills/x/references/guide.md .claude/agents/a.md \
         .claude/rules/r.md .claude/commands/c.md plugins/p/agents/rev.md plugins/p/commands/go.md GEMINI.md \
         plugins/p/agents/sub/deep.md plugins/p/commands/rel/go.md agents/root.md commands/c.md apps/web/.claude/agents/a.md pkg/plugins/q/skills/s/ref.md; do
  mk; code "$f" 'be careful'; wm
  assert_eq "$(refused)" "refused" "I1: a push that sends $f needs the reviews"
done
assert_contains "$OUT" "Next step:" "I1b: the refusal gives a next step"
for f in README.md docs/guide.md tasks/notes.md .claude/wiki/page.md CHANGELOG.md docs/agents/overview.md \
         docs/skills/guide.md docs/commands/cli.md; do
  mk; code "$f" 'words'; wm
  assert_eq "$RC" "0" "I2: a push that sends only $f stays docs-only"
done
mk; code CLAUDE.md 'x'; rr; wm
assert_eq "$RC" "0" "I3: an instruction file with both receipts => writes"

mk; code claude.md 'lower case'; wm
assert_eq "$(refused)" "refused" "I20: a lower-case claude.md counts (a Mac opens it as CLAUDE.md)"
mk; code .Claude/Rules/r.md 'x'; wm
assert_eq "$(refused)" "refused" "I20b: folder names match ignoring case too"

# 2. An instruction file edited after the review voids the receipt.
mk; code app.js 'x'; rr; code AGENTS.md 'new rule'; wm
assert_eq "$(refused)" "refused" "I4: AGENTS.md changed after the review => refuses"
assert_contains "$OUT" "AGENTS.md" "I4b: the message names AGENTS.md"
mk; code app.js 'x'; rr; code NOTES.md 'more'; wm
assert_eq "$RC" "0" "I5: a plain .md changed after the review => writes"
mk; code CLAUDE.md 'rule one'; git -C "$W" push -q origin main; code app.js 'x'; rr; git -C "$W" rm -q CLAUDE.md; git -C "$W" commit -q -m drop; wm
assert_eq "$(refused)" "refused" "I6: CLAUDE.md deleted after the review => refuses"
mk; code CLAUDE.md 'rule one'; git -C "$W" push -q origin main; git -C "$W" mv CLAUDE.md notes.md; git -C "$W" commit -q -m mv; wm
assert_eq "$(refused)" "refused" "I7: CLAUDE.md renamed to a plain .md => not docs-only"

# 3. The list is configurable and fails closed.
mk '{"mainBranch":"main","scoping":{"instructions":["POLICY.md"]}}'; code CLAUDE.md 'x'; wm
assert_eq "$RC" "0" "I8: a repo's own list replaces the default (CLAUDE.md not in it) => docs-only"
mk '{"mainBranch":"main","scoping":{"instructions":["POLICY.md"]}}'; code POLICY.md 'x'; wm
assert_eq "$(refused)" "refused" "I8b: a file in the repo's own list => needs the reviews"
mk '{"mainBranch":"main","scoping":{"instructions":"CLAUDE.md"}}'; code README.md 'x'; wm
assert_eq "$(refused)" "refused" "I9: a malformed list => every .md counts (fail closed)"
mk '{"mainBranch":"main","scoping":{"instructions":[]}}'; code README.md 'x'; wm
assert_eq "$(refused)" "refused" "I9b: an empty list => every .md counts (fail closed)"
for bad in '"CLAUDE.md"' '[]' '["{a,b}.md"]' '[" "]' '[1]' '[":(bogus)AGENTS.md"]' '[" :!x.md"]' '["a.md\nb.md"]'; do
  mk "{\"mainBranch\":\"main\",\"scoping\":{\"instructions\":$bad}}"; RC=0; bash "$SG" run "$W" >/dev/null 2>&1 || RC=$?
  assert_eq "$RC" "2" "I10: the runner rejects scoping.instructions = $bad (exit 2)"
done

mk '{"mainBranch":"main","scoping":{"instructions":[" POLICY.md "]}}'; code POLICY.md 'x'; wm
assert_eq "$(refused)" "refused" "I19: a padded glob in the repo's list still matches"

# 4. docs-only subcommand: committed, staged, unstaged and untracked changes all count.
mk; put README.md 'x'; do_
assert_eq "$RC3" "0" "I11: an untracked README only => docs-only"
assert_contains "$OUT3" "docs-only: yes" "I11b: says yes"
mk; put CLAUDE.md 'x'; do_
assert_eq "$RC3" "1" "I12: an untracked CLAUDE.md => not docs-only"
assert_contains "$OUT3" "CLAUDE.md" "I12b: names the instruction file"
mk; put skills/s/SKILL.md 'x'; git -C "$W" add -A; do_
assert_eq "$RC3" "1" "I13: a staged SKILL.md => not docs-only"
mk; code AGENTS.md 'x'; do_
assert_eq "$RC3" "1" "I14: a committed AGENTS.md => not docs-only"
mk; code CLAUDE.md 'one'; git -C "$W" push -q origin main; put CLAUDE.md 'two'; do_
assert_eq "$RC3" "1" "I15: an unstaged edit to CLAUDE.md => not docs-only"
mk; printf 'old\n' > "$W/notes.txt"; git -C "$W" add -A; git -C "$W" commit -q -m t; git -C "$W" push -q origin main
git -C "$W" mv notes.txt notes.md; git -C "$W" commit -q -m mv; do_; wm
assert_eq "$RC3:$(refused)" "1:refused" "I21: a code file renamed to .md: docs-only and write-marker agree (both say reviews needed)"
mk; put app.js 'x'; do_
assert_eq "$RC3" "1" "I16: a code file => not docs-only"
mk; do_
assert_eq "$RC3" "1" "I17: nothing changed => not docs-only (nothing to classify)"
mk '{"mainBranch":"main","scoping":{"instructions":"bad"}}'; put README.md 'x'; do_
assert_eq "$RC3" "1" "I18: a malformed list => not docs-only (fail closed)"
assert_summary
