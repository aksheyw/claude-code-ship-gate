#!/usr/bin/env bash
set -euo pipefail
# Line-oriented: matches the "-----BEGIN ... PRIVATE KEY" header line, not the whole PEM block.
# Modes (exit 0 clean, 1 match, 2 could not scan -- a scan that cannot run NEVER reads as clean):
#   (none)    every commit a push could send + staged + unstaged + untracked text files   [/shipgate step 3]
#   --marker  ONLY the commits `git push <remote> <protected>` would send                 [write-marker]
#   --stdin   added lines piped in
# KNOWN LIMITS (documented, not fixed): a file with a -diff/binary gitattribute shows "Binary files differ" in
# `git log -p`, so a key inside it is not scanned; there is no allowlist for committed fixture keys; write-marker
# reads the protected tip here and again in sg_marker_write (lib/marker.sh is locked), so a commit landing between
# the two reads is not scanned; with push.recurseSubmodules=check/on-demand a push can also send a submodule's own
# unpushed commits, which this scan never reads (it sees only the parent's gitlink change; 0 of 144 repos under
# ~/Documents/Claude Code use submodules or that setting, survey 2026-10-27).
HERE="$(cd "$(dirname "$0")" && pwd)"
die(){ echo "secret-scan: $*" >&2; exit 2; }
# Byte semantics everywhere: under a UTF-8 locale BSD sed rejects a Latin-1 byte ("illegal byte sequence"), which
# blocked every /shipgate on an untracked note. The patterns are ASCII, so nothing is lost.
export LC_ALL=C
# Read the REAL objects: a `git replace` ref changes what `git log` shows, but a push sends the original commit, so a
# key hidden behind a replacement would be scanned clean and pushed.
export GIT_NO_REPLACE_OBJECTS=1
# Everything to scan goes into ONE temp file and is grepped from there. A here-string whose temp file cannot be
# created fails with status 1, which reads exactly like grep's "no match"; a file we created ourselves cannot.
SCANF=$(mktemp) || die "could not create a temp file to scan from"
RAW=$(mktemp) || { rm -f "$SCANF" || :; die "could not create a temp file to scan from"; }   # || : so set -e cannot exit 1 ("match") first
# The exit status is kept through cleanup: a failing rm inside the EXIT trap would otherwise (set -e) replace a
# clean 0 or a 2 with 1, the "secret found" code.
# Only the final verdict may exit 0 or 1 (it sets DONE=1). Any other way out becomes 2: an abort on an unset name
# under set -u reaches this trap under bash 3.2 with the status of the last command before it, often 0 = "clean";
# a stray set -e exit is an unfinished scan, not a verdict. DONE=0 here also drops a DONE inherited from the caller.
DONE=0; LST=""; ZT=""; ZB=""
trap 'st=$?; [ "${DONE:-0}" = 1 ] || st=2; rm -f "$SCANF" "$RAW" ${LST:+"$LST"} ${ZT:+"$ZT"} ${ZB:+"$ZB"} 2>/dev/null || :; exit "$st"' EXIT
# SCANF is opened ONCE, here, on fd 3. `grep >> "$SCANF"` failing to OPEN the file returns 1 before grep runs,
# which add() read as "no + lines" and the scan then matched over an empty file: clean.
exec 3>>"$SCANF" || die "could not open the scan file for writing"
# add <what> : append the "+" lines of stdin to SCANF. grep 1 = none added; 2+ = it could not read or write => exit 2.
add(){ local rc=0; grep -a '^+' >&3 || rc=$?; [ "$rc" -le 1 ] || die "could not read $1"; }
# v0.5.14: the patterns and safe() sit above the scan so lib/archive-scan.sh can hide a key that is in a file name.
# Case-SENSITIVE token patterns (AWS etc. are uppercase-anchored):
CS_PATTERNS=(
  '(A3T[A-Z0-9]|AKIA|ASIA|ABIA|ACCA)[A-Z2-7]{16}'
  'sk-or-v1-[A-Za-z0-9]{20,}'
  'sk-(proj|svcacct|admin)-[A-Za-z0-9_-]{20,}'
  'ey[A-Za-z0-9_-]{17,}\.ey[A-Za-z0-9_-]{17,}\.[A-Za-z0-9_-]{10,}'
  'gh[pousr]_[0-9A-Za-z]{36}'
  'xox[baprs]-[0-9A-Za-z-]{10,}'
  '(sk|rk)_(test|live)_[0-9A-Za-z]{10,}'
  'AIza[0-9A-Za-z_-]{35}'
  '-----BEGIN[ A-Z]*PRIVATE KEY'
  # P6.15 (2026-09-12): providers this list never covered. A Telegram bot token reached a
  # public remote from a project using this gate on 2026-07-05 and this scanner did not see it.
  'sk-ant-[A-Za-z0-9_-]{20,}'
  'github_pat_[0-9A-Za-z_]{36,}'
  'npm_[0-9A-Za-z]{36}'
  'SG\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}'
  # Telegram bot token. The 8-12 digit bot id, a colon, then a 35-char secret.
  '[0-9]{8,12}:[A-Za-z0-9_-]{35,}'
)
# Case-INSENSITIVE keyword/value pattern:
CI_PATTERNS=(
  '(secret|api[_-]?key|password|access[_-]?token)["'"'"' ]*[:=][ ]*["'"'"'][A-Za-z0-9_+/=-]{20,}'
)
# safe <text> : 0 only if <text> matches none of the patterns. Any grep error counts as a match (hide, never leak).
safe(){ local q rc
  for q in "${CS_PATTERNS[@]}"; do rc=0; grep -qaE -- "$q" <<< "$1" || rc=$?; [ "$rc" = 1 ] || return 1; done
  for q in "${CI_PATTERNS[@]}"; do rc=0; grep -qaiE -- "$q" <<< "$1" || rc=$?; [ "$rc" = 1 ] || return 1; done; }
MODE="${1:-}"
# Where each source ends in SCANF (its line count), so a block can name the file. Best effort: a failed count only
# blurs the label in the message; it never changes what is scanned or the verdict.
NC=""; NS=""; NU=""; NA=""
lines(){ wc -l < "$SCANF" 2>/dev/null | tr -d ' ' || :; }
# stdin is copied to a file first: BSD grep reports a READ error on stdin (e.g. stdin is a directory) as exit 1,
# the same code as "no match"; cat fails loudly instead.
if [ "$MODE" = "--stdin" ]; then cat > "$RAW" || die "could not read standard input"; add "standard input" < "$RAW" || exit 2
else
  . "$HERE/lib/config.sh"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git repo"
  TOP=$(git rev-parse --show-toplevel) || exit 2; cd "$TOP" || exit 2
  P=$(sg_protected_branches "$PWD") || exit 2; P="${P%%$'\n'*}"
  [ -n "$P" ] || die "could not resolve the protected branch -- set mainBranch in .shipgate.json"
  # X = what the push TARGET remote already has (the exact ref, never a glob that spans other remotes or
  # nested names like origin/wip/main). R is ALWAYS origin: /shipgate pushes `git push origin <protected>` (SKILL.md
  # step 9) whatever branch.<P>.remote says, so excluding another remote's history blessed commits origin lacks.
  R=origin
  REMOTES=$(git remote) || die "could not read what this push would send (git remote failed)"
  HAVER=0; case $'\n'"$REMOTES"$'\n' in *$'\n'"$R"$'\n'*) HAVER=1;; esac
  # --marker is the authoritative check, so it asks origin again instead of trusting refs/remotes/origin/*:
  # after `git remote set-url` those refs describe the OLD repository, and a user's narrowed fetch refspec means a
  # plain `git fetch --prune` may never touch refs/remotes/origin/<P>. So it fetches EVERY branch with an explicit
  # refspec into its own namespace (RB), where --prune drops whatever the current origin lacks. /shipgate pushes to
  # origin right after this, so it already needs the network; unreachable => exit 2, no marker.
  # --refmap= stops the configured remote.origin.fetch mapping from ALSO moving the user's refs/remotes/origin/*.
  # The step-3 scan stays offline and reads refs/remotes/origin: it is the early warning, not the gate.
  RB="refs/remotes/$R"
  if [ "$MODE" = "--marker" ] && [ "$HAVER" = 1 ]; then
    RB="refs/shipgate/scan/$R"
    GIT_TERMINAL_PROMPT=0 git fetch --prune --no-tags --quiet --refmap= "$R" "+refs/heads/*:$RB/*" >/dev/null 2>&1 \
      || die "could not read what origin already has (git fetch origin failed: unreachable, no credentials, or a local git error), so what this push would send is unknown"
  fi
  XARGS=(); RANGE=1; FU=""; PU=""
  # refs/remotes/origin/* records what origin's FETCH url has. If origin pushes somewhere else (pushurl, or a
  # pushInsteadOf rewrite), that says nothing about the push destination, so nothing is excluded (fail closed).
  if [ "$HAVER" = 1 ]; then
    FU=$(git remote get-url "$R") || die "could not read origin's url"
    PU=$(git remote get-url --push --all "$R") || die "could not read origin's push url"
  fi
  if [ -n "$FU" ] && [ "$PU" != "$FU" ]; then XARGS=()                             # push goes elsewhere: scan everything reachable
  elif git rev-parse --verify --quiet "$RB/$P" >/dev/null 2>&1; then XARGS=(--not "$RB/$P")
  elif [ "$HAVER" = 1 ]; then XARGS=(--not "--glob=$RB/*")                         # first push of P: never re-scan what R has
  elif [ -n "$REMOTES" ]; then XARGS=()                                            # R does not exist: scan everything reachable
  else RANGE=0; fi                                                                 # no remotes at all: no committed range
  HAVEP=0; git rev-parse --verify --quiet "refs/heads/$P" >/dev/null 2>&1 && HAVEP=1
  # HEAD is left out ONLY when its branch has no commit yet (a new repo): nothing committed can be sent, and the
  # staged/untracked scan below still runs. A branch ref naming a missing object still resolves here and fails in
  # git log below (exit 2); a HEAD that is neither must not be skipped.
  HAVEH=1; git rev-parse --verify --quiet HEAD >/dev/null 2>&1 || HAVEH=0
  [ "$HAVEH" = 1 ] || git symbolic-ref -q HEAD >/dev/null 2>&1 || die "could not read HEAD"
  TIPS=(); [ "$HAVEH" = 1 ] && TIPS=(HEAD); [ "$HAVEP" = 1 ] && TIPS+=("refs/heads/$P")
  if [ "$MODE" = "--marker" ]; then
    [ "$HAVEP" = 1 ] || die "could not read what this push would send: no local branch '$P' -- set mainBranch in .shipgate.json"
    TIPS=("refs/heads/$P")
  fi
  [ "${#TIPS[@]}" -gt 0 ] || RANGE=0                                              # no commit anywhere yet
  # User config must not change what is read: --root (and log.showRoot) keep the root commit's patch,
  # --no-ext-diff/--no-textconv keep a configured external diff or textconv from replacing the real lines.
  GD=(--no-color --no-ext-diff --no-textconv)
  if [ "$RANGE" = 1 ]; then
    git -c log.showRoot=true log --root -p --cc "${GD[@]}" --format= "${TIPS[@]}" ${XARGS[@]+"${XARGS[@]}"} > "$RAW" \
      || die "could not read what this push would send (git log failed)"
    add "the commits this push would send" < "$RAW" || exit 2; NC=$(lines)
  fi
  if [ "$MODE" != "--marker" ]; then
    git diff --cached -U0 "${GD[@]}" > "$RAW" || die "could not read the staged diff"
    add "the staged diff" < "$RAW" || exit 2; NS=$(lines)
    git diff -U0 "${GD[@]}" > "$RAW" || die "could not read the unstaged diff"
    add "the unstaged diff" < "$RAW" || exit 2; NU=$(lines)
    LST=$(mktemp) || die "could not create a temp file to scan from"
    # The list is counted as it is written: every -z entry ends in a NUL. `read` ends the loop the same way on EOF
    # and on a read error, so the entries read are checked against that count: fewer means files went unread => exit 2.
    WANT=$(git ls-files --others --exclude-standard -z | tee "$LST" | tr -cd '\000' | wc -c) || die "could not list untracked files"
    WANT=$((WANT))                                                               # BSD wc pads with spaces
  fi
  # v0.5.14: zip files, from the same places as the text above (lib/archive-scan.sh). They go after the diffs and
  # before the untracked text, because where() names a match's source by its line range (NA ends this part).
  # -m with log.diffMerges=separate: a merge's own new files are listed against each parent, whatever the user's
  # log.diffMerges says, on git older than 2.31 too (no --diff-merges there). log.showSignature=false: signature text
  # would otherwise come before the first entry of a signed commit and hide it.
  . "$HERE/lib/archive-scan.sh"
  if [ "$RANGE" = 1 ]; then
    sg_zip_raw_list "a commit this push would send" -c log.showRoot=true -c log.diffMerges=separate \
      -c log.showSignature=false log --root -m --format= "${TIPS[@]}" ${XARGS[@]+"${XARGS[@]}"}
  fi
  if [ "$MODE" != "--marker" ]; then
    sg_zip_raw_list "staged change" diff --cached
    sg_zip_raw_list "unstaged change" diff
    sg_zip_untracked "$LST"
  fi
  NA=$(lines)
  if [ "$MODE" != "--marker" ]; then
    # Opened explicitly: a failed `done < "$LST"` did not stop the script, and the scan went on as clean.
    exec 4< "$LST" || die "could not open the untracked-file list"
    GOT=0
    # Regular, non-symlink, NUL-free files only: a dangling symlink, nested repo, dir or fifo must neither
    # abort the scan nor hang it.
    while IFS= read -r -u 4 -d '' f; do
      GOT=$((GOT+1))
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      [ "$(LC_ALL=C tr -d '\000' < "$f" | wc -c)" = "$(wc -c < "$f")" ] || continue
      sed 's/^/+/' "$f" >&3 || die "could not read untracked file: $f"
    done
    exec 4<&-
    [ "$GOT" -eq "$WANT" ] || die "could not read the whole untracked-file list ($GOT of $WANT entries)"
  fi
fi
found=0
# where <grep flag> <pattern> : print where the pattern matched (at most 5 places), never the matched text.
# Diff lines are named by the last "+++ " file header before them; untracked files are grepped again for line numbers.
# ponytail: an ADDED content line that itself starts with "++ " looks like a header and can mislabel the file after
# it -- parse the full diff (with its "--- " lines) if that ever misleads someone. Because such a "name" is file
# content, every line is checked by safe() before it is printed, so a key cannot leak through it.
where(){ local flag="$1" p="$2" out f n
  grep -n"$flag"E -- "$p" "$SCANF" | cut -d: -f1 > "$RAW" || return 1             # RAW is free once scanning is done
  out=$(awk -v mode="$MODE" -v nc="$NC" -v ns="$NS" -v nu="$NU" -v na="$NA" '
    NR == FNR { hit[$1] = 1; next }
    { if (mode == "--stdin") s = "standard input"
      else if (nc != "" && FNR <= nc + 0) s = "a commit this push would send"
      else if (ns != "" && FNR <= ns + 0) s = "staged change"
      else if (nu != "" && FNR <= nu + 0) s = "unstaged change"
      else if (na != "" && FNR <= na + 0) s = "inside a zip file"
      else if (nu != "") s = "U"
      else s = "unknown source" }
    s != last { hdr = ""; last = s }
    s != "U" && /^[+][+][+] / { hdr = substr($0, 5) }
    hit[FNR] { if (s == "U") { u = 1; next }
      k = (s == "standard input") ? s : s ": " (hdr == "" ? "unknown file" : hdr)
      if (!(k in seen)) { seen[k] = 1; print k } }
    END { if (u) print "U" }' "$RAW" "$SCANF") || return 1
  case "$out" in U|*$'\n'U)                                                       # awk ends with U: untracked hits
    out=${out%U}; out=${out%$'\n'}
    while IFS= read -r -d '' f; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      [ "$(tr -d '\000' < "$f" | wc -c)" = "$(wc -c < "$f")" ] || continue
      for n in $(grep -n"$flag"E -- "$p" "$f" | cut -d: -f1); do out="$out"$'\n'"untracked file $f, line $n"; done
    done < "$LST";;
  esac
  out=${out#$'\n'}; [ -n "$out" ] || return 1
  n=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  printf '%s\n' "$out" | sed -n '1,5p' > "$RAW" || return 1
  while IFS= read -r f; do
    if safe "$f"; then echo "  where: $f"; else echo "  where: (name hidden: it looks like a secret itself)"; fi
  done < "$RAW"
  [ "$n" -le 5 ] || echo "  where: ... $((n - 5)) more not shown"; }
scan_pat(){ local flag="$1" p="$2" rc=0; grep -q"$flag"E -- "$p" "$SCANF" || rc=$?   # a file, never printf|grep -q (SIGPIPE under pipefail)
  case "$rc" in
    0) echo "SECRET MATCH: /$p/"; found=1
       # Everything after the SECRET MATCH line is written from a subshell whose status is ignored: a failure, or a
       # reader that closed the pipe after the first line (SIGPIPE), can end only the subshell, never the verdict.
       ( where "$flag" "$p" || echo "  where: could not tell which file this is in" ) || :;;
    1) :;; *) die "grep failed (rc $rc)";; esac; }
for p in "${CS_PATTERNS[@]}"; do scan_pat a "$p"; done
for p in "${CI_PATTERNS[@]}"; do scan_pat ai "$p"; done
DONE=1; exit "$found"
