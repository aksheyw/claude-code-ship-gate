#!/usr/bin/env bash
# v0.5.9 (N4): a deploy config one folder down (a monorepo's web/ app) was missed, so detect said "no deploy target"
# while every push to main deployed to Vercel production (Blog F-S159-10, F-S186-1: web/vercel.json).
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"; . "$DIR/assert.sh"; . "$DIR/../lib/detect.sh"
A=$(mktemp -d); mkdir -p "$A/web"; : > "$A/web/vercel.json"
assert_contains "$(sg_detect_deploy "$A")" "Vercel" "N4: web/vercel.json => Vercel"
assert_contains "$(sg_detect_deploy "$A")" "web" "N4: ...and names the folder"
B=$(mktemp -d); mkdir -p "$B/site/.vercel"
assert_contains "$(sg_detect_deploy "$B")" "Vercel" "N4: site/.vercel => Vercel"
C=$(mktemp -d); mkdir -p "$C/docs"; : > "$C/docs/netlify.toml"
assert_contains "$(sg_detect_deploy "$C")" "Netlify" "N4: docs/netlify.toml => Netlify"
E=$(mktemp -d); mkdir -p "$E/node_modules/pkg"; : > "$E/node_modules/pkg/vercel.json"; mkdir -p "$E/node_modules/.vercel"
assert_eq "$(sg_detect_deploy "$E")" "" "N4: node_modules is never a deploy target"
F=$(mktemp -d); mkdir -p "$F/web"; : > "$F/web/vercel.json"; : > "$F/firebase.json"
assert_eq "$(sg_detect_deploy "$F")" "Firebase" "N4: a root config wins over a subfolder one"
G=$(mktemp -d); mkdir -p "$G/apps/site"; : > "$G/apps/site/vercel.json"
assert_eq "$(sg_detect_deploy "$G")" "" "N4: two folders down is out of scope (documented limit)"
H=$(mktemp -d)
assert_eq "$(sg_detect_deploy "$H")" "" "N4: an empty repo => no deploy target"
assert_summary
