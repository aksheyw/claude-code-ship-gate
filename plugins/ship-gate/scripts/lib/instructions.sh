#!/usr/bin/env bash
# v0.5.13 (wish-list N8): instruction files count as code. A .md file that tells an AI agent how to behave (CLAUDE.md,
# AGENTS.md, a skill, an agent or rule file) changes what the agent does, so the judgment gates review it like code.
# Plain docs keep the docs-only shortcut. The list is scoping.instructions (git glob pathspecs, defaults in config.sh);
# git does the matching, as for `when` suites, ignoring case (a Mac opens claude.md as CLAUDE.md). Any doubt about the
# list fails closed: every .md counts. Not detected: a plain .md file that an instruction file pulls in with @import.

# The valid-list predicate SG_INSTR_OK lives in config.sh, beside sg_config_structure_ok, which also uses it.

# sg_instr_globs <root>: the instruction globs, one per line. A list that cannot be read or is malformed prints the
# fail-closed list (every .md file).
sg_instr_globs(){ local out
  out=$(sg_config_get "$1" '.scoping.instructions as $l | if ($l | '"$SG_INSTR_OK"') then $l[] | gsub("^\\s+|\\s+$";"") else error("bad list") end' 2>/dev/null) || out=""
  [ -n "$out" ] || out='**/*.md'
  printf '%s\n' "$out"; }

# sg_instr_git <root> <git diff|ls-files args...>: run git with the instruction globs as glob pathspecs (bash 3.2: no
# mapfile, and the array is never empty).
sg_instr_git(){ local root="$1" g globs=(); shift
  while IFS= read -r g; do [ -n "$g" ] && globs+=("$g"); done < <(sg_instr_globs "$root")
  [ "${#globs[@]}" -gt 0 ] || globs=('**/*.md')
  git -C "$root" --glob-pathspecs --icase-pathspecs -c core.quotePath=false "$@" -- "${globs[@]}" 2>/dev/null; }

# sg_instr_diff <root> <a> <b>: instruction files whose content differs between two trees or commits (a deletion
# counts). Exit non-zero when git cannot tell.
sg_instr_diff(){ sg_instr_git "$1" diff --no-renames --ignore-submodules=none --name-only "$2" "$3"; }

# docs-only [dir]: exit 0 when every file in the change (committed since the push base, staged, unstaged, untracked)
# is .md and none is an instruction file; exit 1 otherwise, saying why. /shipgate step 2 asks this instead of judging
# globs itself. Reports only; never gates a push (write-marker re-checks what the push sends).
sg_docs_only(){ local dir="$1" root base files ins a b c d
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || { echo "docs-only: no (not a git repo)"; return 2; }
  base=$(sg_push_base "$root")
  # The same four sources as sg_changed_files, with rename pairing off as in write-marker: a rename shows both names.
  files=$( { if [ -n "$base" ]; then git -C "$root" -c core.quotePath=false diff --no-renames --name-only "$base" HEAD; fi
    git -C "$root" -c core.quotePath=false diff --no-renames --name-only
    git -C "$root" -c core.quotePath=false diff --cached --no-renames --name-only
    git -C "$root" -c core.quotePath=false ls-files --others --exclude-standard; } 2>/dev/null | awk 'NF' | LC_ALL=C sort -u)
  [ -n "$files" ] || { echo "docs-only: no (no changed files)"; return 1; }
  printf '%s\n' "$files" | sg_only_md || { echo "docs-only: no (a changed file is not .md)"; return 1; }
  a=""; if [ -n "$base" ]; then a=$(sg_instr_git "$root" diff --no-renames --name-only "$base" HEAD) || { echo "docs-only: no (could not read the change)"; return 1; }; fi
  b=$(sg_instr_git "$root" diff --no-renames --name-only) || { echo "docs-only: no (could not read the change)"; return 1; }
  c=$(sg_instr_git "$root" diff --cached --no-renames --name-only) || { echo "docs-only: no (could not read the change)"; return 1; }
  d=$(sg_instr_git "$root" ls-files --others --exclude-standard) || { echo "docs-only: no (could not read the change)"; return 1; }
  ins=$(printf '%s\n%s\n%s\n%s\n' "$a" "$b" "$c" "$d" | awk 'NF' | LC_ALL=C sort -u)
  if [ -n "$ins" ]; then
    echo "docs-only: no (instruction files count as code; scoping.instructions)"
    printf '%s\n' "$ins" | sed 's/^/instruction file: /'
    return 1
  fi
  echo "docs-only: yes"; }
