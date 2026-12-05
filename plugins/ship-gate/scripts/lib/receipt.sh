#!/usr/bin/env bash
# v0.5.11 (wish-list N2): review receipts. The judgment gates (codeReview, security) are run by an agent, and measured
# 2026-12-04 the agent called its own review helpers in 2 of 7 runs (security: 0 of 7) and reviewed "by hand" instead.
# Each helper skill now records a receipt when it finishes; write-marker refuses to bless a push without one.
# A receipt is keyed to the CONTENT reviewed (a git tree of the working copy, untracked files included), not to a
# commit, because /shipgate reviews before it commits. It still matches if only plain .md files changed afterwards:
# the docs-only rule (SKILL.md step 2) already skips the judgment gates for those. v0.5.13: an instruction file
# (scoping.instructions: CLAUDE.md, AGENTS.md, skills, agent and rule files) is not plain docs and voids the receipt.
# Not a defence against forgery: the agent can run review-receipt itself. It makes skipping the helpers a visible,
# deliberate act instead of a silent default.

sg_receipt_path(){ printf '%s/receipt-%s.json\n' "$(dirname "$(sg_marker_path "$1")")" "$2"; }

# The tree the working copy would commit right now (tracked changes + untracked, ignored files excluded). Uses a
# throwaway index so the real index is untouched. Prints nothing and returns 1 when it cannot tell.
sg_worktree_tree(){ local root="$1" idx t=""
  idx=$(mktemp "${TMPDIR:-/tmp}/sg-idx.XXXXXX" 2>/dev/null) || return 1
  rm -f "$idx"
  # A repo with no commit yet starts from an empty index; any other HEAD that does not read is an error.
  if { if git -C "$root" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then GIT_INDEX_FILE="$idx" git -C "$root" read-tree HEAD >/dev/null 2>&1
       else git -C "$root" symbolic-ref -q HEAD >/dev/null 2>&1; fi; } \
     && GIT_INDEX_FILE="$idx" git -C "$root" add -A >/dev/null 2>&1; then
    t=$(GIT_INDEX_FILE="$idx" git -C "$root" write-tree 2>/dev/null) || t=""
  fi
  rm -f "$idx"
  [ -n "$t" ] || return 1
  printf '%s\n' "$t"; }

# sg_only_md: read paths on stdin; succeed iff there is at least one and every one ends in .md.
sg_only_md(){ awk 'BEGIN { n = 0; bad = 0 } NF { n++; if ($0 !~ /\.md$/) bad = 1 } END { exit (n > 0 && !bad) ? 0 : 1 }'; }


# The tree the real index holds (what "git commit" without -a would commit), read from a copy so the real index is
# untouched. Lets a reviewed partial commit match while follow-up edits stay unstaged. Returns 1 when there is none.
sg_index_tree(){ local root="$1" src idx t=""
  src=$(git -C "$root" rev-parse --git-path index 2>/dev/null) || return 1
  case "$src" in /*) ;; *) src="$root/$src" ;; esac
  [ -f "$src" ] || return 1
  idx=$(mktemp "${TMPDIR:-/tmp}/sg-idx.XXXXXX" 2>/dev/null) || return 1
  if cp "$src" "$idx" 2>/dev/null; then t=$(GIT_INDEX_FILE="$idx" git -C "$root" write-tree 2>/dev/null) || t=""; fi
  rm -f "$idx"
  [ -n "$t" ] || return 1
  printf '%s\n' "$t"; }

# The tree the reviewer diffed against: the base of the changed-files manifest (sg_push_base), else HEAD, else empty.
sg_review_base_tree(){ local root="$1" b
  b=$(sg_push_base "$root" 2>/dev/null) || b=""
  if [ -n "$b" ]; then git -C "$root" rev-parse --verify --quiet "$b^{tree}" 2>/dev/null; return; fi
  if git -C "$root" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then git -C "$root" rev-parse --verify --quiet "HEAD^{tree}" 2>/dev/null; return; fi
  git -C "$root" hash-object -t tree /dev/null 2>/dev/null; }

# review-receipt <dir> <gate> <verdict>
sg_receipt_write(){ local dir="$1" gate="$2" verdict="$3" root tree itree rbase f
  case "$gate" in codeReview|security) ;; *) echo "ship-gate: review-receipt: the gate must be codeReview or security (got '$gate')" >&2; return 2 ;; esac
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || { echo "ship-gate: review-receipt: not a git repo" >&2; return 2; }
  f=$(sg_receipt_path "$root" "$gate")
  case "$verdict" in
    Approve|approve|APPROVE) verdict=Approve ;;
    Warning|warning|WARNING) verdict=Warning ;;
    # A Block also clears an earlier approval of this gate, so it cannot bless the content the reviewer just blocked.
    Block|block|BLOCK) rm -f "$f"; echo "ship-gate: a Block is not recorded (any earlier $gate receipt is cleared). The ship stops here: fix the findings, then run the review again." >&2; return 1 ;;
    *) echo "ship-gate: review-receipt: the verdict must be Approve, Warning or Block (got '$verdict')" >&2; return 2 ;;
  esac
  tree=$(sg_worktree_tree "$root") || { echo "ship-gate: review-receipt: could not read the working copy, no receipt recorded" >&2; return 2; }
  itree=$(sg_index_tree "$root") || itree=""
  rbase=$(sg_review_base_tree "$root") || rbase=""
  [ -n "$rbase" ] || { echo "ship-gate: review-receipt: could not read what the review was compared against, no receipt recorded" >&2; return 2; }
  mkdir -p "$(dirname "$f")"
  jq -n --arg g "$gate" --arg v "$verdict" --arg t "$tree" --arg i "$itree" --arg b "$rbase" --argjson ts "$(date +%s)" \
    '{gate:$g,verdict:$v,tree:$t,itree:$i,rbase:$b,ts:$ts}' > "$f" \
    || { echo "ship-gate: review-receipt: could not write $f" >&2; return 2; }
  echo "ship-gate: $gate receipt recorded ($verdict)"; }

# sg_paths <a> <b>: the paths whose content differs between two trees, sorted, minus plain .md files (an instruction
# file stays in). Rename detection and the user's submodule-ignore setting are both off, so a rename to .md or a
# submodule update cannot hide. Exit 1 = unreadable.
sg_paths(){ local out ins
  out=$(git -C "$SG_ROOT" -c core.quotePath=false diff --no-renames --ignore-submodules=none --name-only "$1" "$2" 2>/dev/null) || return 1
  ins=$(sg_instr_diff "$SG_ROOT" "$1" "$2") || return 1
  { printf '%s\n' "$out" | awk 'NF && !/\.md$/'; printf '%s\n' "$ins" | awk 'NF'; } | LC_ALL=C sort -u; }

# sg_receipts_check <root> <branch>: 0 = every enabled judgment gate has a receipt matching what <branch> would ship.
# Prints the reason and the next step on stderr otherwise. Any read failure fails closed.
sg_receipts_check(){ local root="$1" branch="$2" ins tip ttree gate off base cb ss fu="" pu="" f v t it rb ts now age diffs d2 extra pushed helper up miss=""
  SG_ROOT="$root"
  tip=$(git -C "$root" rev-parse --verify --quiet "$branch^{commit}" 2>/dev/null) || tip=""
  [ -n "$tip" ] || { echo "ship-gate: marker NOT written: cannot resolve '$branch' to check the review receipts." >&2; return 1; }
  ttree=$(git -C "$root" rev-parse "$tip^{tree}" 2>/dev/null) || { echo "ship-gate: marker NOT written: cannot read the tree of $branch." >&2; return 1; }
  # What this push sends: every file whose content differs between origin's copy of <branch> and the tip (a tree diff,
  # so a merge counts, and so does a feature branch already pushed to origin as a backup). Origin's copy is the one
  # the write-marker secret scan has just fetched (refs/shipgate/scan/origin: a fresh read, not the user's
  # refs/remotes/origin, which can be stale or describe an old url). No fresh copy (secret scan disabled, origin
  # pushes to another url, origin lacks <branch>, no origin): every file the tip's history ever touched counts, so a
  # deletion counts too, and there is no docs-only or nothing-to-send shortcut.
  base=""
  ss=$(sg_config_get "$root" '.gates.secretScan.enabled == false' 2>/dev/null) || ss=false
  if [ "$ss" != true ] && fu=$(git -C "$root" remote get-url origin 2>/dev/null) \
     && pu=$(git -C "$root" remote get-url --push --all origin 2>/dev/null) && [ "$fu" = "$pu" ] \
     && git -C "$root" rev-parse --verify --quiet "refs/shipgate/scan/origin/$branch^{commit}" >/dev/null 2>&1; then
    base="refs/shipgate/scan/origin/$branch"
  fi
  if [ -n "$base" ]; then
    pushed=$(git -C "$root" -c core.quotePath=false diff --no-renames --ignore-submodules=none --name-only "$base" "$tip" 2>/dev/null) || pushed="(unreadable)"
  else
    # ponytail: reads every path in the tip's history, fine for normal repos; switch to a bounded walk past ~100k commits
    pushed=$(git -C "$root" -c core.quotePath=false log --format= --name-only --no-renames "$tip" 2>/dev/null) || pushed="(unreadable)"
  fi
  [ "$pushed" = "(unreadable)" ] || pushed=$(printf '%s\n' "$pushed" | awk 'NF' | LC_ALL=C sort -u) || pushed="(unreadable)"
  if [ "$pushed" = "(unreadable)" ]; then
    printf 'ship-gate: marker NOT written: could not read which files this push sends, so the review receipts cannot be checked.\nNext step: check that git works in this repo (git status), then run write-marker again.\n' >&2; return 1
  fi
  # Nothing to send (the tip's content equals origin's), or a docs-only push (every file it sends is .md and none is an
  # instruction file): the judgment gates do not apply (SKILL.md step 2). Only when origin's copy is known.
  if [ -n "$base" ] && { [ -z "$pushed" ] || { printf '%s\n' "$pushed" | sg_only_md && ins=$(sg_instr_diff "$root" "$base" "$tip") && [ -z "$ins" ]; }; }; then return 0; fi
  # What the coverage check compares the review base against: origin's fresh copy; else, when the scan read origin and
  # origin lacks <branch>, the empty tree (everything ships); else (scan off, or origin pushes to another url) the
  # user's refs/remotes/origin/<branch> as a best effort, or the empty tree when even that is missing. No origin
  # remote at all: /shipgate cannot push there, so no coverage check.
  cb="$base"
  if [ -z "$cb" ] && git -C "$root" remote get-url origin >/dev/null 2>&1; then
    if [ "$ss" != true ] && [ "$fu" = "$pu" ]; then cb=$(git -C "$root" hash-object -t tree /dev/null 2>/dev/null) || cb=""
    elif git -C "$root" rev-parse --verify --quiet "refs/remotes/origin/$branch^{commit}" >/dev/null 2>&1; then cb="refs/remotes/origin/$branch"
    else cb=$(git -C "$root" hash-object -t tree /dev/null 2>/dev/null) || cb=""; fi
    [ -n "$cb" ] || { echo "ship-gate: marker NOT written: could not build the empty tree to check review coverage." >&2; return 1; }
  fi
  now=$(date +%s)
  for gate in codeReview security; do
    # Only a JSON false turns a gate off (the string "false" does not), as in the runner's config guard.
    off=$(sg_config_get "$root" ".gates.$gate.enabled == false" 2>/dev/null) || off=false
    [ "$off" = "true" ] && continue
    up=$(sg_config_get "$root" ".gates.$gate.upgrade" 2>/dev/null) || up=""
    case "$up" in ''|null) helper=$(sg_config_get "$root" ".gates.$gate.skill" 2>/dev/null) || helper="" ;; *) helper="$up" ;; esac
    case "$helper" in ''|null) if [ "$gate" = codeReview ]; then helper=ship-review; else helper=ship-security; fi ;; esac
    f=$(sg_receipt_path "$root" "$gate")
    if [ ! -f "$f" ]; then miss="$miss
  - $gate: no receipt. Run the $helper skill (Skill tool) on this change; it records the receipt when it finishes."; continue; fi
    v=$(jq -r '.verdict // empty' "$f" 2>/dev/null) || v=""
    t=$(jq -r '.tree // empty' "$f" 2>/dev/null) || t=""
    it=$(jq -r '.itree // empty' "$f" 2>/dev/null) || it=""
    rb=$(jq -r '.rbase // empty' "$f" 2>/dev/null) || rb=""
    ts=$(jq -r '.ts // empty' "$f" 2>/dev/null) || ts=""
    case "$ts" in ''|*[!0-9]*) ts="" ;; esac
    if [ -z "$t" ] || [ -z "$rb" ] || [ -z "$ts" ] || [ "${#ts}" -gt 12 ]; then miss="$miss
  - $gate: the receipt cannot be read. Run the $helper skill again."; continue; fi
    case "$v" in Approve|Warning) ;; *) miss="$miss
  - $gate: the receipt's verdict is '$v', not Approve or Warning. Fix the findings and run the $helper skill again."; continue ;; esac
    age=$((now - 10#$ts))
    if [ "$age" -lt -60 ] || [ "$age" -gt 86400 ]; then miss="$miss
  - $gate: the receipt is more than a day old (or dated in the future). Run the $helper skill again."; continue; fi
    # 1. Content: a file this push sends must be as the review saw it, in the working copy or in the index (a reviewed
    #    partial commit). A file the push does not send (an uncommitted leftover) and .md files do not matter.
    diffs=$(sg_paths "$t" "$ttree") || diffs="(unreadable)"
    if [ "$diffs" != "(unreadable)" ] && [ -n "$diffs" ] && [ -n "$it" ]; then
      d2=$(sg_paths "$it" "$ttree") || d2="(unreadable)"
      [ "$d2" = "(unreadable)" ] || [ -n "$d2" ] || diffs=""
    fi
    [ "$diffs" = "(unreadable)" ] || [ -z "$diffs" ] || diffs=$(LC_ALL=C comm -12 <(printf '%s\n' "$diffs") <(printf '%s\n' "$pushed")) || diffs="(unreadable)"
    if [ -n "$diffs" ]; then miss="$miss
  - $gate: the code changed after the review ($(printf '%s\n' "$diffs" | head -3 | tr '\n' ' ')). Run the $helper skill again on the current change."; continue; fi
    # 2. Coverage: the review compared against its base (rb). A file origin lacks that was already in that base (a
    #    commit on the local protected branch not pushed yet) was never in the diff the reviewer read.
    if [ -n "$cb" ]; then
      extra=$(sg_paths "$cb" "$rb") || extra="(unreadable)"
      [ "$extra" = "(unreadable)" ] || [ -z "$extra" ] || extra=$(LC_ALL=C comm -12 <(printf '%s\n' "$extra") <(printf '%s\n' "$pushed")) || extra="(unreadable)"
      if [ -n "$extra" ]; then miss="$miss
  - $gate: the review did not cover $(printf '%s\n' "$extra" | head -3 | tr '\n' ' ')(already committed locally but not on origin when the review ran). Run the $helper skill again from $branch."; continue; fi
    fi
  done
  [ -z "$miss" ] && return 0
  printf 'ship-gate: marker NOT written: a judgment gate has no matching review receipt.%s\nNext step: run each skill named above on this change, then run write-marker again. Do not record a receipt by hand: the receipt is the proof that the review ran.\n' "$miss" >&2
  return 1; }
