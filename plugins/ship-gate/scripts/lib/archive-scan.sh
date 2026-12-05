#!/usr/bin/env bash
# v0.5.14 (wish-list N10): the secret scan looks inside zip files. Design: docs/reviews/2026-12-05-v0514-zip-scan/DESIGN.md.
# git shows a zip as "Binary files differ" and the untracked-file scan skips files with a NUL byte, so a key inside a
# zip shipped unscanned. Sourced by secret-scan.sh, which provides die(), safe(), fd 3 (the scan file), RAW, and ZT/ZB
# (temp files its EXIT trap removes). A file is a zip when its first 4 bytes are PK\003\004, whatever its name.
# KNOWN LIMITS: a zip inside a zip is read as compressed bytes only; tar, gz, 7z, rar and Git LFS pointers are not
# opened; a match names the zip, not the entry inside it; entries are read as one stream, so the end of one entry and
# the start of the next can join into a match, and so can two fields split by NUL bytes inside one entry (a false
# alarm, never a miss); a "++ " line inside a zipped patch can make where: name the wrong zip (the text scan's own ponytail).
# ponytail: one git cat-file per changed blob to read its first bytes; fine for a push of ~1,000 files. Batch it with
# git cat-file --batch if a push ever takes noticeably longer to scan.

# sg_zip_check <file>: 0 = a zip, 1 = not a zip, 2 = could not read it.
sg_zip_check(){ local m
  [ -r "$1" ] || return 2
  m=$(od -An -tx1 -N4 "$1" 2>/dev/null) || return 2
  m=$(printf '%s' "$m" | tr -d ' \n\t') || return 2
  [ "$m" = 504b0304 ]; }

# sg_zip_tmp : make sure ZT and ZB exist (created once, removed by secret-scan.sh's EXIT trap).
sg_zip_tmp(){ [ -n "${ZT:-}" ] || ZT=$(mktemp) || die "could not create a temp file to scan from"
  [ -n "${ZB:-}" ] || ZB=$(mktemp) || die "could not create a temp file to scan from"; }

# sg_zip_show <text> : the text, or a stand-in when it looks like a secret itself (an error must never print a key).
sg_zip_show(){ if safe "$1"; then printf '%s' "$1"; else printf '%s' "a file whose name looks like a secret itself"; fi; }

# sg_zip_out <file> : append <file> to fd 3, every line prefixed "+", NUL bytes deleted (so UTF-16 text reads as
# text), and always ending in a newline (so the next "+++" header starts its own line).
sg_zip_out(){ { tr -d '\000' < "$1" | sed 's/^/+/' && printf '\n'; } >&3; }

# sg_zip_add <zip> <label> : write "+++ <label>", then every entry name, every entry's content and the zip's raw bytes
# (comments) to fd 3. <zip> is always a temp copy: unzip reads [ ] * ? in an archive NAME as a pattern, so a real path
# like report[1].zip could open report1.zip instead. Exit 2 (via die) when the zip cannot be read whole.
sg_zip_add(){ local f="$1" label="$2" shown rc=0
  shown=$(sg_zip_show "$label")
  command -v unzip >/dev/null 2>&1 && command -v zipinfo >/dev/null 2>&1 \
    || die "$shown is a zip file and unzip is not installed, so what is inside it cannot be scanned (install unzip)"
  zipinfo -v "$f" > "$ZT" 2>/dev/null || die "could not read inside $shown: it is not a whole zip file"
  # Measured: unzip skips a locked entry with exit 1 and no message when another entry is open, so locks are checked
  # here, before the exit code is trusted.
  grep -q 'file security status: *encrypted' "$ZT" || rc=$?
  case "$rc" in 0) die "could not read inside $shown: it is locked with a password, so it cannot be scanned";;
    1) ;; *) die "could not read inside $shown (grep failed)";; esac
  printf '+++ %s\n' "$label" >&3 || die "could not write the scan file"
  unzip -Z1 "$f" > "$ZT" 2>/dev/null || die "could not list the files inside $shown"
  sg_zip_out "$ZT" || die "could not read the file names inside $shown"
  # One read of the whole archive: entry names with [ or * are patterns to unzip, so naming entries could miss one.
  # -P '' answers a password prompt with nothing, so a run with a terminal can never stop and wait.
  rc=0; unzip -qq -p -P '' "$f" < /dev/null > "$ZT" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || die "could not read inside $shown (unzip exit $rc)"
  sg_zip_out "$ZT" || die "could not read inside $shown"
  # The raw bytes too: the archive comment, entry comments and any bytes before the first entry are not file content,
  # so unzip -p never prints them (measured: a key in the zip comment was missed).
  sg_zip_out "$f" || die "could not read $shown"; }

# sg_zip_one <file> <label> : open <file> if it is a zip, from a temp copy (see sg_zip_add).
sg_zip_one(){ local rc=0
  sg_zip_check "$1" || rc=$?
  case "$rc" in 0) ;; 1) return 0;; *) die "could not read $(sg_zip_show "$2")";; esac
  [ "$1" = "$ZB" ] || cp "$1" "$ZB" 2>/dev/null || die "could not copy $(sg_zip_show "$2") to scan it"
  sg_zip_add "$ZB" "$2"; }

# sg_zip_from_raw <source> <entries> : read "git ... --raw -z" output on fd 5 and open every added or changed file
# that is a zip. A rename or copy lists two paths. A new-side id of all zeros means the working copy (read from disk).
# <entries> is the number of NUL-ended entries in the list: fewer read means a read error ended the loop early.
sg_zip_from_raw(){ local src="$1" want="$2" got=0 tok path seen=" " f
  while IFS= read -r -u 5 -d '' tok; do
    got=$((got+1))
    case "$tok" in :*) ;; *) continue;; esac
    local -a m=(${tok#:})                                                       # old mode, new mode, old id, new id, status
    [ "${#m[@]}" -ge 5 ] || die "could not read the list of changed files"
    case "${m[4]}" in R*|C*) IFS= read -r -u 5 -d '' path || die "could not read the list of changed files (a name was cut short)"
      got=$((got+1));; esac
    IFS= read -r -u 5 -d '' path || die "could not read the list of changed files (a name was cut short)"
    got=$((got+1))
    case "${m[4]}" in D*) continue;; esac
    case "${m[1]}" in 100644|100755) ;; *) continue;; esac                         # a symlink or a submodule is not a file
    # Same id on both sides (a pure rename or copy, or a mode change) adds nothing new. Never for the working copy:
    # there the new id is all zeros, and a "git add -N" file has zeros on both sides (found by the automated review).
    [ -z "${m[3]//0/}" ] || [ "${m[2]}" != "${m[3]}" ] || continue
    sg_zip_tmp
    if [ -z "${m[3]//0/}" ]; then
      f="./$path"; [ -f "$f" ] && [ ! -L "$f" ] || continue
    else
      case "$seen" in *" ${m[3]} "*) continue;; esac; seen="$seen${m[3]} "
      git cat-file blob "${m[3]}" > "$ZB" 2>/dev/null || die "could not read $(sg_zip_show "$path") from git"
      f="$ZB"
    fi
    sg_zip_one "$f" "$path ($src)"
  done
  [ "$got" -eq "$want" ] || die "could not read the whole list of changed files in $src ($got of $want entries)"; }

# sg_nul_count <file> <what> : the number of NUL bytes in <file>; exit 2 naming <what> when it cannot be read.
sg_nul_count(){ local n; n=$(tr -cd '\000' < "$1" | wc -c) || die "could not read $2"; echo $((n)); }

# sg_zip_untracked <list> : open every untracked regular file in the NUL-separated list that is a zip.
sg_zip_untracked(){ local f want got=0
  want=$(sg_nul_count "$1" "the untracked-file list")
  exec 5< "$1" || die "could not open the untracked-file list"
  while IFS= read -r -u 5 -d '' f; do
    got=$((got+1))
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    sg_zip_tmp; sg_zip_one "./$f" "$f (untracked file)"
  done
  exec 5<&-
  [ "$got" -eq "$want" ] || die "could not read the whole untracked-file list ($got of $want entries)"; }

# sg_zip_raw_list <source> <git args...> : run git with --raw -z --no-abbrev -M into RAW, then open its zips.
# -M (explicit, whatever diff.renames says) shows a pure rename as one entry with the same id on both sides.
sg_zip_raw_list(){ local src="$1"; shift
  git "$@" --raw -z --no-abbrev -M > "$RAW" || die "could not read the list of files in $src (git failed)"
  exec 5< "$RAW" || die "could not open the list of files in $src"
  sg_zip_from_raw "$src" "$(sg_nul_count "$RAW" "the list of files in $src")"
  exec 5<&-; }
