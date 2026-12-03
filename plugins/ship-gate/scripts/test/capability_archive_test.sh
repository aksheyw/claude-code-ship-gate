#!/usr/bin/env bash
# v0.5.9 (N6): capability discovery matched files by name anywhere, so old tests or a package.json under archive/
# raised a drift warning for a suite nobody runs (resume repo, 2026-08-25: four archive/ package.json files counted).
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; . "$DIR/../lib/detect.sh"
R=$(mktemp -d); cd "$R"; git init -q
mkdir -p archive/old src docs/archive; : > archive/old/test_a.py; : > docs/archive/b.test.ts; : > src/test_c.py
git add -A; git commit -q -m x
OUT=$(sg_capability_files "$R" tests)
assert_contains "$OUT" "src/test_c.py" "N6: a real test file is still found (control)"
case "$OUT" in *archive/old/test_a.py*) assert_eq "listed" "skipped" "N6: archive/ at the root is skipped" ;; *) assert_eq ok ok "N6: archive/ at the root is skipped" ;; esac
case "$OUT" in *docs/archive/b.test.ts*) assert_eq "listed" "skipped" "N6: a nested archive/ is skipped" ;; *) assert_eq ok ok "N6: a nested archive/ is skipped" ;; esac
# The find fallback (not a git repo) skips archive/ too.
P=$(mktemp -d); mkdir -p "$P/archive" "$P/src"; : > "$P/archive/test_d.py"; : > "$P/src/test_e.py"
OUTP=$(sg_capability_files "$P" tests)
assert_contains "$OUTP" "src/test_e.py" "N6: find fallback still finds a real test (control)"
case "$OUTP" in *archive/test_d.py*) assert_eq "listed" "skipped" "N6: find fallback skips archive/" ;; *) assert_eq ok ok "N6: find fallback skips archive/" ;; esac
# A folder merely CONTAINING the word is not skipped.
mkdir -p "$R/archiver"; : > "$R/archiver/test_f.py"; git -C "$R" add -A; git -C "$R" commit -q -m y
assert_contains "$(sg_capability_files "$R" tests)" "archiver/test_f.py" "N6: archiver/ is not archive/"
assert_summary
