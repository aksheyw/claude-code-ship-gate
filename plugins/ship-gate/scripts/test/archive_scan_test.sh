#!/usr/bin/env bash
# v0.5.14 (wish-list N10): the secret scan looks inside zip files. Design: docs/reviews/2026-12-05-v0514-zip-scan/DESIGN.md.
# Threat model: a solo developer's own pushes. The bug class is fail-open: a key inside a zip reaches a remote unscanned.
# Fixtures: a repo plus a bare "remote" advanced by FETCHING into it. This file never runs `git push`.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"
SCAN="$DIR/../secret-scan.sh"
export SHIPGATE_GLOBAL_CONFIG=/nonexistent/shipgate.json; unset SHIPGATE_MAIN_BRANCH || true
ROOT=$(mktemp -d); ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT
command -v zip >/dev/null 2>&1 || { echo "zip is needed to build the fixtures"; exit 2; }
KEY="sk-or-v1-$(printf 'a%.0s' {1..40})"
N=0
# mk -> W (work repo, branch main) and UP (bare remote "origin" holding main at the base commit).
mk(){ local base; N=$((N+1)); base="$ROOT/r$N"; mkdir -p "$base"
  W="$base/work"; UP="$base/up.git"
  git init -q -b main "$W"; git init -q --bare "$UP"
  echo base > "$W/base.txt"; git -C "$W" add base.txt; git -C "$W" commit -q -m base
  git -C "$UP" fetch -q "$W" main:main; git -C "$W" remote add origin "$UP"; git -C "$W" fetch -q origin; }
# mkzip <zip path> <entry name> <entry text> [zip flags...] : build a zip holding one entry, from a scratch folder.
mkzip(){ local z="$1" e="$2" t="$3" s; shift 3; s=$(mktemp -d "$ROOT/z.XXXXXX")
  mkdir -p "$s/$(dirname "$e")"; printf '%s\n' "$t" > "$s/$e"
  ( cd "$s" && zip -q -X "$@" out.zip "$e" ); mkdir -p "$(dirname "$z")"; mv "$s/out.zip" "$z"; rm -rf "$s"; }
scan(){ RC=0; OUT=$( cd "$W" && bash "$SCAN" "$@" 2>&1 ) || RC=$?; }
commit_zip(){ git -C "$W" add -- "$1"; git -C "$W" commit -q -m "add $1"; }

# Z1: an untracked zip holding a key.
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "Z1: untracked zip with a key => rc 1"
assert_contains "$OUT" "b.zip" "Z1: the message names the zip"
case "$OUT" in *"$KEY"*) assert_eq leaked no "Z1: the key text is never printed";; *) assert_eq ok ok "Z1: no leak";; esac

# Z2: the same zip without a key is clean (control).
mk; mkzip "$W/b.zip" k.txt "nothing here"; scan
assert_eq "$RC" "0" "Z2: untracked clean zip => rc 0"

# Z3: a committed zip, not yet on origin, default mode.
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; commit_zip b.zip; scan
assert_eq "$RC" "1" "Z3: committed zip with a key => rc 1"
assert_contains "$OUT" "b.zip" "Z3: names the zip"

# Z4: the same in --marker mode (the check write-marker runs).
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; commit_zip b.zip; scan --marker
assert_eq "$RC" "1" "Z4: --marker, committed zip with a key => rc 1"

# Z5: a zip already on origin is not scanned again, like every other pushed file (range control).
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; commit_zip b.zip
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
echo ok > "$W/ok.txt"; git -C "$W" add ok.txt; git -C "$W" commit -q -m ok; scan --marker
assert_eq "$RC" "0" "Z5: zip with a key already on origin, clean new commit => rc 0"

# Z6: a staged zip.
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; git -C "$W" add b.zip; scan
assert_eq "$RC" "1" "Z6: staged zip with a key => rc 1"

# Z7: a tracked, pushed, clean zip changed in the working copy only (unstaged).
mk; mkzip "$W/b.zip" k.txt "clean"; commit_zip b.zip
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
mkzip "$W/b.zip" k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "Z7: unstaged change to a zip adds a key => rc 1"

# Z8: the file is a zip whatever its name (a .plugin bundle).
mk; mkzip "$W/skills.plugin" k.txt "k=\"$KEY\""; commit_zip skills.plugin; scan --marker
assert_eq "$RC" "1" "Z8: a zip named .plugin is opened => rc 1"

# Z9: the key is in an entry NAME, not in the content.
mk; mkzip "$W/b.zip" "$KEY.txt" "fine"; scan
assert_eq "$RC" "1" "Z9: key in an entry name => rc 1"
case "$OUT" in *"$KEY"*) assert_eq leaked no "Z9: the key text is never printed";; *) assert_eq ok ok "Z9: no leak";; esac

# Z10: a zip locked with a password cannot be read, so it can never read as clean.
mk; mkzip "$W/b.zip" k.txt "nothing" -P pw; scan
assert_eq "$RC" "2" "Z10: locked zip => rc 2"
assert_contains "$OUT" "password" "Z10: the message says it is locked with a password"

# Z11: one locked entry and one open entry. unzip skips the locked one with exit 1 and no message (measured).
mk; mkzip "$W/b.zip" k.txt "nothing" -P pw; s=$(mktemp -d "$ROOT/z.XXXXXX"); echo open > "$s/o.txt"
( cd "$s" && zip -q -X "$W/b.zip" o.txt ); scan
assert_eq "$RC" "2" "Z11: zip with one locked entry => rc 2"

# Z12: a file that starts like a zip but is cut short.
mk; mkzip "$ROOT/full.zip" k.txt "$(printf 'x%.0s' {1..300})"; head -c 60 "$ROOT/full.zip" > "$W/b.zip"; commit_zip b.zip; scan --marker
assert_eq "$RC" "2" "Z12: corrupt zip in a commit => rc 2"

# Z13: an empty zip has nothing inside (control: not an error).
mk; { printf 'PK\005\006'; head -c 18 /dev/zero; } > "$W/e.zip"; commit_zip e.zip; scan --marker
assert_eq "$RC" "0" "Z13: empty zip => rc 0"

# Z14: a zip with a binary entry (NUL bytes) and no key is clean, and the scan finishes.
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); head -c 4096 /dev/zero > "$s/bin.dat"; echo text > "$s/t.txt"
( cd "$s" && zip -q -X "$W/b.zip" bin.dat t.txt ); commit_zip b.zip; scan --marker
assert_eq "$RC" "0" "Z14: zip with a binary entry, no key => rc 0"

# Z15: a key in the second of two entries (the whole archive is read, not just the first entry).
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); echo a > "$s/a.txt"; printf 'k="%s"\n' "$KEY" > "$s/z.txt"
( cd "$s" && zip -q -X "$W/b.zip" a.txt z.txt ); scan
assert_eq "$RC" "1" "Z15: key in the second entry => rc 1"

# Z16: an entry name with glob characters does not hide its content.
mk; mkzip "$W/b.zip" "d/we[ird]*.txt" "k=\"$KEY\""; scan
assert_eq "$RC" "1" "Z16: key in an entry whose name has [ and * => rc 1"

# Z17: a zip deleted in the commits is not read (nothing to send) and is no error.
mk; mkzip "$W/b.zip" k.txt "clean"; commit_zip b.zip
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
git -C "$W" rm -q b.zip; git -C "$W" commit -q -m rm; scan --marker
assert_eq "$RC" "0" "Z17: deleted zip => rc 0"

# Z18: no unzip on PATH. A zip present => rc 2 naming unzip; no zip => the scan still runs clean.
NB="$ROOT/nounzip"; mkdir -p "$NB"
IFS=: read -r -a PD <<< "$PATH"
for d in "${PD[@]}"; do [ -d "$d" ] || continue
  for x in "$d"/*; do b=${x##*/}; case "$b" in unzip|zipinfo|funzip|unzipsfx) continue;; esac
    [ -x "$x" ] && [ ! -e "$NB/$b" ] && ln -s "$x" "$NB/$b" 2>/dev/null || :; done; done
mk; mkzip "$W/b.zip" k.txt "clean"; RC=0; OUT=$( cd "$W" && PATH="$NB" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "2" "Z18: zip present, unzip missing => rc 2"
assert_contains "$OUT" "unzip" "Z18: the message names unzip"
mk; echo fine > "$W/f.txt"; RC=0; OUT=$( cd "$W" && PATH="$NB" bash "$SCAN" 2>&1 ) || RC=$?
assert_eq "$RC" "0" "Z18b: no zip, unzip missing => rc 0"

# Z19: a key in a zip that arrives through a merge commit only (the merge's own new content).
mk; git -C "$W" checkout -q -b side; echo s > "$W/s.txt"; git -C "$W" add s.txt; git -C "$W" commit -q -m s
git -C "$W" checkout -q main; echo m > "$W/m.txt"; git -C "$W" add m.txt; git -C "$W" commit -q -m m
git -C "$W" merge -q --no-commit side >/dev/null 2>&1 || :; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; git -C "$W" add b.zip
git -C "$W" commit -q -m merge; scan --marker
assert_eq "$RC" "1" "Z19: zip added inside a merge commit => rc 1"

# Z20: a docx-style file (a zip of XML) is opened too.
mk; mkzip "$W/r.docx" word/document.xml "<w:t>password=\"$(printf 'Q%.0s' {1..24})\"</w:t>"; commit_zip r.docx; scan --marker
assert_eq "$RC" "1" "Z20: key-value secret inside a .docx => rc 1"

# Z21: a key on the same line as a NUL byte inside an entry (the NUL becomes a line break, so nothing after it is lost).
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); printf 'bin\000k="%s"\n' "$KEY" > "$s/mixed.bin"
( cd "$s" && zip -q -X "$W/b.zip" mixed.bin ); scan
assert_eq "$RC" "1" "Z21: key after a NUL byte on the same line => rc 1"

# Z22: a key in the zip's own comment (not a file inside it; unzip -p never prints it).
mk; mkzip "$W/b.zip" k.txt "fine"; printf 'k="%s"\n' "$KEY" | zip -q -z "$W/b.zip"; scan
assert_eq "$RC" "1" "Z22: key in the zip comment => rc 1"

# Z23: an entry unzip cannot unpack (compression method patched to 99; unzip exits 81). Stored entries, no extra
# fields: local header 30 + name 6 + data 4 = 40 bytes each, so the central directory starts at byte 80.
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); printf 'aaa\n' > "$s/s1.txt"; printf 'bbb\n' > "$s/s2.txt"
( cd "$s" && zip -q -0 -X "$W/b.zip" s1.txt s2.txt )
printf 'c\000' | dd of="$W/b.zip" bs=1 seek=8 conv=notrunc 2>/dev/null
printf 'c\000' | dd of="$W/b.zip" bs=1 seek=90 conv=notrunc 2>/dev/null; scan
assert_eq "$RC" "2" "Z23: an entry unzip cannot unpack => rc 2"

# Z24: a submodule pointer (gitlink) in the commits is not a file and is no error (control).
mk; SUBC=$(git -C "$W" rev-parse HEAD); git -C "$W" update-index --add --cacheinfo "160000,$SUBC,sub"
git -C "$W" commit -q -m sub; scan --marker
assert_eq "$RC" "0" "Z24: a gitlink in the commits => rc 0"

# --- Review fixes (TRIAGE.md). Each test below was run RED against 028669c before its fix. ---
# Z25 (Codex 2): a bracket in the zip's own name is a pattern to unzip, which then opened report1.zip instead.
mk; mkzip "$W/report[1].zip" k.txt "k=\"$KEY\""; mkzip "$W/report1.zip" k.txt "clean"; scan
assert_eq "$RC" "1" "Z25: key in report[1].zip beside a clean report1.zip => rc 1"

# Z26 (Codex 1): log.showSignature=true prints signature text before the first raw record of a signed commit.
if command -v ssh-keygen >/dev/null 2>&1; then
  mk; ssh-keygen -q -t ed25519 -N '' -f "$ROOT/sk$N" >/dev/null
  git -C "$W" config gpg.format ssh; git -C "$W" config user.signingkey "$ROOT/sk$N.pub"; git -C "$W" config log.showSignature true
  mkzip "$W/b.zip" k.txt "k=\"$KEY\""; git -C "$W" add b.zip; git -C "$W" commit -q -S -m signed; scan --marker
  assert_eq "$RC" "1" "Z26: signed commit adding a zip with a key, log.showSignature=true => rc 1"
else assert_eq skipped skipped "Z26: ssh-keygen missing, skipped"; fi

# Z27 (Codex 3): a UTF-16LE text file (a Windows export) inside a zip.
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); printf 'k="%s"\n' "$KEY" | iconv -f UTF-8 -t UTF-16LE > "$s/cfg.txt"
( cd "$s" && zip -q -X "$W/b.zip" cfg.txt ); scan
assert_eq "$RC" "1" "Z27: key in a UTF-16LE file inside a zip => rc 1"

# Z28 (Codex 5): a pure rename of a locked zip that origin already has adds nothing new.
mk; mkzip "$W/old.zip" k.txt "nothing" -P pw; commit_zip old.zip
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
git -C "$W" mv old.zip new.zip; git -C "$W" commit -q -m mv; scan --marker
assert_eq "$RC" "0" "Z28: pure rename of a pushed locked zip => rc 0"

# Z29 (Codex 9, agy 2): a zip whose comment has no final newline must not swallow the next zip's label.
mk; mkzip "$W/a.zip" k.txt "clean"; printf 'no newline' | zip -q -z "$W/a.zip"; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; scan
assert_eq "$RC" "1" "Z29: key in b.zip => rc 1"
assert_contains "$OUT" "where: inside a zip file: b.zip" "Z29: the hit is labelled b.zip, not a.zip"

# Z30 (Codex 8): a key in a locked zip's own file name is never printed by the error.
mk; mkzip "$W/$KEY.zip" k.txt "nothing" -P pw; scan
assert_eq "$RC" "2" "Z30: locked zip => rc 2"
case "$OUT" in *"$KEY"*) assert_eq leaked no "Z30: the key in the name is never printed";; *) assert_eq ok ok "Z30: no leak";; esac

# Z31: a zip renamed AND changed (a key added) is read, and named by its new path.
# Stored (-0) with a large shared entry, so git sees a rename (similarity well over 50%), not a delete plus an add.
mk; s=$(mktemp -d "$ROOT/z.XXXXXX"); for i in $(seq 1 300); do echo "shared line $i"; done > "$s/big.txt"
( cd "$s" && zip -q -0 -X "$W/old.zip" big.txt ); commit_zip old.zip
git -C "$UP" fetch -q "$W" main:main; git -C "$W" fetch -q origin
git -C "$W" mv old.zip new.zip; printf 'k="%s"\n' "$KEY" > "$s/k2.txt"
( cd "$s" && zip -q -0 -X "$W/new.zip" k2.txt ); git -C "$W" add new.zip; git -C "$W" commit -q -m mv
assert_contains "$(git -C "$W" show -M --raw --format= HEAD)" "R0" "Z31 fixture: git lists it as a rename"
scan --marker
assert_eq "$RC" "1" "Z31: renamed and changed zip with a key => rc 1"
assert_contains "$OUT" "new.zip" "Z31: named by its new path"

# Z32: the user's log.diffMerges=combined does not change how merges are listed.
mk; git -C "$W" config log.diffMerges combined
git -C "$W" checkout -q -b side; echo s > "$W/s.txt"; git -C "$W" add s.txt; git -C "$W" commit -q -m s
git -C "$W" checkout -q main; echo m > "$W/m.txt"; git -C "$W" add m.txt; git -C "$W" commit -q -m m
git -C "$W" merge -q --no-commit side >/dev/null 2>&1 || :; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; git -C "$W" add b.zip
git -C "$W" commit -q -m merge; scan --marker
assert_eq "$RC" "1" "Z32: zip added in a merge, log.diffMerges=combined => rc 1"

# Z33: a zip marked with git add -N (intent to add) is read: its index side is empty, its new side is the disk file.
mk; mkzip "$W/b.zip" k.txt "k=\"$KEY\""; git -C "$W" add -N b.zip; scan
assert_eq "$RC" "1" "Z33: intent-to-add zip with a key => rc 1"

assert_summary
