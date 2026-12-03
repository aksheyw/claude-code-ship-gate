#!/usr/bin/env bash
# v0.5.8: /ship was renamed /shipgate because Claude Code's built-in /ship hides a personal skill named "ship".
# install-local.sh must retire an OLD ship-gate copy at ~/.claude/skills/ship (move it OUT of the skills tree,
# never delete it), leave anything that is not ship-gate's alone, and refuse to overwrite a foreign "shipgate".
# Bash 3.2 compatible. Fake HOME contains a space.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"
INSTALLER="$DIR/../../../../install-local.sh"

newhome(){ local b; b=$(mktemp -d); mkdir -p "$b/has space/.claude/skills"; printf '{}' > "$b/has space/.claude/settings.json"; printf '%s' "$b/has space"; }
ours_old(){ mkdir -p "$1/.claude/skills/ship"; printf -- '---\nname: ship\n---\nYou are the ship-gate orchestrator.\nbash "/x/plugins/ship-gate/scripts/ship-gate.sh" run .\n' > "$1/.claude/skills/ship/SKILL.md"; }
backups(){ find "$1/.claude/.shipgate-backups" -mindepth 1 -maxdepth 1 -type d -name '*-ship-skill*' 2>/dev/null | wc -l | tr -d ' '; }

# T1: our old copy is moved out of the skills tree; the new skill is installed.
H=$(newhome); ours_old "$H"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T1: install exits 0"
assert_eq "$([ -e "$H/.claude/skills/ship" ] && echo present || echo absent)" "absent" "T1: old ship-gate copy removed from skills/"
assert_eq "$(backups "$H")" "1" "T1: exactly one backup under ~/.claude/.shipgate-backups"
assert_eq "$(find "$H/.claude/.shipgate-backups" -path '*-ship-skill*/SKILL.md' | wc -l | tr -d ' ')" "1" "T1: backup holds the old SKILL.md"
assert_eq "$([ -f "$H/.claude/skills/shipgate/SKILL.md" ] && echo yes || echo no)" "yes" "T1: shipgate installed"

# T2: when the backup name is already taken, the installer picks a new one and never nests into the old one.
# Deterministic: pre-create a backup folder for every second of the next 5 minutes, so the name WILL collide.
ours_old "$H"
BKR="$H/.claude/.shipgate-backups"; now=$(date +%s); i=0
while [ "$i" -le 300 ]; do
  s=$(date -r "$((now+i))" +%Y%m%d-%H%M%S 2>/dev/null || date -d "@$((now+i))" +%Y%m%d-%H%M%S)
  mkdir -p "$BKR/$s-ship-skill"; i=$((i+1))
done
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T2: re-install exits 0"
assert_eq "$(find "$BKR" -mindepth 1 -maxdepth 1 -type d -name '*-ship-skill.1' | wc -l | tr -d ' ')" "1" "T2: collision => a new suffixed backup"
assert_eq "$(find "$BKR" -mindepth 1 -maxdepth 1 -type d -name '*-ship-skill.1' -exec test -f '{}/SKILL.md' ';' -print | wc -l | tr -d ' ')" "1" "T2: the suffixed backup holds SKILL.md"
assert_eq "$(find "$BKR" -mindepth 2 -type d -name 'ship' | wc -l | tr -d ' ')" "0" "T2: nothing nested inside an existing backup"

# T3: a foreign skill named ship (not ship-gate's) is left untouched.
H=$(newhome); mkdir -p "$H/.claude/skills/ship"; printf 'mine\n' > "$H/.claude/skills/ship/SKILL.md"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T3: install exits 0"
assert_eq "$(cat "$H/.claude/skills/ship/SKILL.md")" "mine" "T3: foreign ship skill untouched"
assert_eq "$(backups "$H")" "0" "T3: no backup made"

# T4: a symlinked ship dir is left alone even when it points at ship-gate.
H=$(newhome); T=$(mktemp -d); ours_old "$T"; ln -s "$T/.claude/skills/ship" "$H/.claude/skills/ship"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T4: install exits 0"
assert_eq "$([ -L "$H/.claude/skills/ship" ] && echo link || echo gone)" "link" "T4: symlink left in place"
assert_eq "$(backups "$H")" "0" "T4: no backup made"

# T5: a foreign ~/.claude/skills/shipgate is never overwritten; install refuses before copying anything.
H=$(newhome); mkdir -p "$H/.claude/skills/shipgate"; printf 'theirs\n' > "$H/.claude/skills/shipgate/SKILL.md"; ours_old "$H"
rc=0; out=$(HOME="$H" bash "$INSTALLER" --yes --no-default-on 2>&1) || rc=$?
assert_eq "$([ "$rc" -ne 0 ] && echo nonzero || echo zero)" "nonzero" "T5: install refuses (non-zero exit)"
assert_contains "$out" "skills/shipgate" "T5: error names the conflicting folder"
assert_eq "$(cat "$H/.claude/skills/shipgate/SKILL.md")" "theirs" "T5: foreign shipgate untouched"
assert_eq "$([ -e "$H/.claude/skills/ship-init" ] && echo yes || echo no)" "no" "T5: nothing installed"
assert_eq "$([ -d "$H/.claude/skills/ship" ] && [ ! -L "$H/.claude/skills/ship" ] && echo kept || echo moved)" "kept" "T5: old ship copy not moved on refusal"

# T3b: a foreign ship skill that merely MENTIONS scripts/ship-gate.sh (a custom wrapper) is still left alone.
H=$(newhome); mkdir -p "$H/.claude/skills/ship"; printf -- '---\nname: ship\n---\nMy wrapper: bash scripts/ship-gate.sh run\n' > "$H/.claude/skills/ship/SKILL.md"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T3b: install exits 0"
assert_eq "$([ -d "$H/.claude/skills/ship" ] && echo kept || echo moved)" "kept" "T3b: wrapper that mentions the runner is not moved"
assert_eq "$(backups "$H")" "0" "T3b: no backup made"

# T5b: a foreign shipgate that mentions scripts/ship-gate.sh is still refused, not overwritten.
H=$(newhome); mkdir -p "$H/.claude/skills/shipgate"; printf -- '---\nname: shipgate\n---\nmine: bash scripts/ship-gate.sh\n' > "$H/.claude/skills/shipgate/SKILL.md"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$([ "$rc" -ne 0 ] && echo nonzero || echo zero)" "nonzero" "T5b: install refuses"
assert_contains "$(cat "$H/.claude/skills/shipgate/SKILL.md")" "mine: bash" "T5b: foreign shipgate untouched"
rc=0; out=$(HOME="$H" bash "$INSTALLER" --yes --no-default-on 2>&1) || rc=$?
assert_contains "$out" "is not a ship-gate install" "T5b: refused for the right reason"

# T3c: a user's skill that QUOTES both markers in its body, but whose header names something else, is left alone.
H=$(newhome); mkdir -p "$H/.claude/skills/ship"; printf -- '---\nname: my-ship\n---\nname: ship\nYou are the ship-gate orchestrator.\n' > "$H/.claude/skills/ship/SKILL.md"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T3c: install exits 0"
assert_eq "$([ -d "$H/.claude/skills/ship" ] && echo kept || echo moved)" "kept" "T3c: name outside the header does not count"

# T4b: a real ship folder whose SKILL.md is a symlink to a ship-gate copy is left alone.
H=$(newhome); T=$(mktemp -d); ours_old "$T"; mkdir -p "$H/.claude/skills/ship"; ln -s "$T/.claude/skills/ship/SKILL.md" "$H/.claude/skills/ship/SKILL.md"
rc=0; HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "0" "T4b: install exits 0"
assert_eq "$([ -L "$H/.claude/skills/ship/SKILL.md" ] && echo kept || echo moved)" "kept" "T4b: symlinked SKILL.md left alone"

# T6: a clean home never gets a ship stub, and no backup folder.
H=$(newhome)
HOME="$H" bash "$INSTALLER" --yes --no-default-on >/dev/null 2>&1
assert_eq "$([ -e "$H/.claude/skills/ship" ] && echo present || echo absent)" "absent" "T6: Mode A does not install the ship stub"
assert_eq "$([ -e "$H/.claude/.shipgate-backups" ] && echo present || echo absent)" "absent" "T6: no backups folder on a clean home"

assert_summary
