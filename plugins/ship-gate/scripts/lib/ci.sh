#!/usr/bin/env bash
# v0.5.12: CI before merge (opt-in: gates.ci.enabled). Engineering teams run the build server's tests on a branch and
# block the merge when they fail. /shipgate merges on the laptop and pushes the protected branch itself, so CI only saw a
# change once it was already there: dev CI was red on main from 2026-10-27 to 2026-12-03 while every local run passed.
# ci-wait waits for the GitHub Actions runs of a commit already pushed to a non-protected branch and records a receipt
# keyed to that commit's TREE (the merge commit /shipgate makes has the same tree when the branch is up to date with the
# protected branch). write-marker refuses (exit 5) unless the receipt matches the tree being shipped.
# Not a defence against forgery (the agent could write the receipt itself); it makes skipping CI a deliberate act.

sg_ci_receipt_path(){ printf '%s/ci.json\n' "$(dirname "$(sg_marker_path "$1")")"; }

# owner/repo of origin when origin is on github.com (https or ssh form); prints nothing otherwise. Reads the configured
# url (not url.insteadOf rewrites), since that is the repo GitHub Actions runs for.
sg_ci_repo(){ local u
  u=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 1
  u="${u%/}"; u="${u%.git}"
  case "$u" in
    https://github.com/*) u="${u#https://github.com/}" ;;
    http://github.com/*) u="${u#http://github.com/}" ;;
    git@github.com:*) u="${u#git@github.com:}" ;;
    ssh://git@github.com/*) u="${u#ssh://git@github.com/}" ;;
    *) return 1 ;;
  esac
  case "$u" in */*/*|/*|*/|'') return 1 ;; */*) printf '%s\n' "$u" ;; *) return 1 ;; esac; }

# sg_ci_list <repo> <sha>: one line per state for the newest run of each workflow on <sha> ("N <count>", "A <age of the
# oldest run in s>", then "P|S|K|F <workflow>"). Prints why and the next step, and returns 1, when gh fails or its
# output is not the expected JSON array.
sg_ci_list(){ local repo="$1" sha="$2" out
  if ! out=$(gh run list -R "$repo" --commit "$sha" --limit 100 --json databaseId,workflowDatabaseId,workflowName,status,conclusion,createdAt,headSha,url 2>&1); then
    printf 'ship-gate: ci-wait: gh could not list the CI runs: %s\nNext step: check "gh auth status" and the network, then run ci-wait again.\n' "$(printf '%s' "$out" | head -3 | tr '\n' ' ')" >&2; return 1
  fi
  # Newest run per workflow, for this exact commit only. A summary line per state, or "ERR" when gh's output is not
  # the expected JSON array.
  out=$(printf '%s' "$out" | jq -r --arg s "$sha" '
    if type != "array" then "ERR" else
    [ .[] | select(type == "object" and .headSha == $s) ] | group_by(.workflowDatabaseId // .workflowName) | map(max_by(.createdAt)) as $r
    | "N \($r | length)",
      (if ($r | length) > 0 then "A \(now - ($r | map(.createdAt | fromdateiso8601) | min) | floor)" else empty end),
      ($r[] | if .status != "completed" then "P \(.workflowName)"
              elif .conclusion == "success" then "S \(.workflowName)"
              elif .conclusion == "skipped" or .conclusion == "neutral" then "K \(.workflowName)"
              else "F \(.workflowName) (\(.conclusion)): \(.url)" end)
    end' 2>/dev/null) || out="ERR"
  case "$out" in ERR*|'') printf 'ship-gate: ci-wait: could not read the list of CI runs from gh.\nNext step: run "gh run list --commit %s" to see what gh returns.\n' "$sha" >&2; return 1 ;; esac
  printf '%s\n' "$out"; }

# sg_ci_timings <root>: "<timeout s> <poll s> <settle s>". gates.ci.timeoutMinutes (default 20); the SHIPGATE_CI_*
# variables exist for the tests. Any value that is not a plain number falls back to the default.
sg_ci_timings(){ local root="$1" tmo poll settle
  tmo=$(sg_config_get "$root" '.gates.ci.timeoutMinutes // 20' 2>/dev/null) || tmo=20
  case "$tmo" in ''|*[!0-9]*) tmo=20 ;; esac; [ "${#tmo}" -le 4 ] || tmo=20
  tmo=$((10#$tmo * 60)); case "${SHIPGATE_CI_TIMEOUT_SECONDS:-}" in ''|*[!0-9]*) ;; *) tmo=$((10#$SHIPGATE_CI_TIMEOUT_SECONDS)) ;; esac
  poll="${SHIPGATE_CI_POLL_SECONDS:-15}"; case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  settle="${SHIPGATE_CI_SETTLE_SECONDS:-60}"; case "$settle" in ''|*[!0-9]*) settle=60 ;; esac
  printf '%s %s %s\n' "$tmo" "$poll" "$settle"; }

# sg_ci_timeout_msg <sha> <timeout s> <run count> <pending workflows>: why ci-wait stopped at its time limit, and what next.
sg_ci_timeout_msg(){ local sha="$1" tmo="$2" nruns="$3" pend="$4"
  if [ "${nruns:-0}" = 0 ]; then
    printf 'ship-gate: no CI run found for %s after %s s.\nNext step: push the commit to a branch that is not protected (git push origin <branch>) and check that the CI workflow runs on pushes to that branch, then run ci-wait again.\n' "$(printf '%.12s' "$sha")" "$tmo" >&2
  else
    [ -n "$pend" ] || pend="(finished, but the list has not settled yet)"
    printf 'ship-gate: CI is still running on %s after %s s: %s\nNext step: run ci-wait again to keep waiting.\n' "$(printf '%.12s' "$sha")" "$tmo" "$(printf '%s\n' "$pend" | tr '\n' ' ')" >&2
  fi
}

# ci-wait <dir> [rev]: wait for every workflow's newest run on <rev> (default HEAD) to finish. 0 = all passed (at least
# one success, none failed): a CI receipt is recorded. Otherwise prints why and the next step, and clears any receipt.
sg_ci_wait(){ local dir="$1" rev="${2:-HEAD}" root sha tree repo f tmo poll deadline out bad="" pend nruns ok now prev="" grace=0 age settled settle
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || { echo "ship-gate: ci-wait: not a git repo" >&2; return 2; }
  f=$(sg_ci_receipt_path "$root"); rm -f "$f"
  sha=$(git -C "$root" rev-parse --verify --quiet "$rev^{commit}" 2>/dev/null) || sha=""
  [ -n "$sha" ] || { echo "ship-gate: ci-wait: cannot resolve '$rev' to a commit" >&2; return 2; }
  tree=$(git -C "$root" rev-parse "$sha^{tree}" 2>/dev/null) || { echo "ship-gate: ci-wait: cannot read the tree of $rev" >&2; return 2; }
  command -v gh >/dev/null 2>&1 || { printf 'ship-gate: ci-wait needs the GitHub CLI (gh), which is not installed.\nNext step: install gh and run "gh auth login", or set gates.ci.enabled to false in .shipgate.json.\n' >&2; return 2; }
  repo=$(sg_ci_repo "$root") || repo=""
  [ -n "$repo" ] || { printf 'ship-gate: ci-wait: origin is not a GitHub repo, so there is no GitHub Actions run to wait for.\nNext step: set gates.ci.enabled to false in .shipgate.json for this repo.\n' >&2; return 2; }
  read -r tmo poll settle <<EOF
$(sg_ci_timings "$root")
EOF
  deadline=$(( $(date +%s) + tmo ))
  echo "ship-gate: waiting for CI on $(printf '%.12s' "$sha") ($repo, up to $((tmo / 60)) min)" >&2
  while :; do
    out=$(sg_ci_list "$repo" "$sha") || return 1
    nruns=$(printf '%s\n' "$out" | sed -n 's/^N //p'); age=$(printf '%s\n' "$out" | sed -n 's/^A //p')
    out=$(printf '%s\n' "$out" | grep -v '^A ' || true)
    # GitHub creates every workflow's run for a push within seconds, but not at once. Decide only once the first run
    # is at least settle seconds old (default 60), so a workflow registered late is still in the list.
    case "$age" in ''|*[!0-9-]*) age=0 ;; esac; settled=0; [ "$age" -ge "$settle" ] && settled=1
    bad=$(printf '%s\n' "$out" | sed -n 's/^F //p')
    pend=$(printf '%s\n' "$out" | sed -n 's/^P //p'); ok=$(printf '%s\n' "$out" | grep -c '^S ' || true)
    if [ -n "$bad" ]; then
      printf 'ship-gate: CI FAILED on %s:\n%s\nNext step: open the run, fix the failure, commit, push the branch again, then run ci-wait again.\n' "$(printf '%.12s' "$sha")" "$(printf '%s\n' "$bad" | sed 's/^/  - /')" >&2; return 1
    fi
    # Every run listed has finished. GitHub registers each workflow's run a few seconds after the push, so a short
    # workflow can finish before another one appears: decide only when a later list shows the same finished set.
    if [ "${nruns:-0}" != 0 ] && [ -z "$pend" ] && { [ "$out" != "$prev" ] || [ "$settled" = 0 ]; }; then prev="$out"
    elif [ "${nruns:-0}" != 0 ] && [ -z "$pend" ]; then
      if [ "$ok" -gt 0 ]; then
        mkdir -p "$(dirname "$f")"
        jq -n --arg s "$sha" --arg t "$tree" --arg r "$repo" --argjson ts "$(date +%s)" '{sha:$s,tree:$t,repo:$r,conclusion:"success",ts:$ts}' > "$f" \
          || { echo "ship-gate: ci-wait: could not write $f" >&2; return 2; }
        echo "ship-gate: CI passed on $(printf '%.12s' "$sha"); CI receipt recorded" >&2; return 0
      fi
      printf 'ship-gate: no CI run passed on %s (every run was skipped).\nNext step: make the CI workflow run its tests on pushes to this branch, push again, then run ci-wait again.\n' "$(printf '%.12s' "$sha")" >&2; return 1
    fi
    now=$(date +%s)
    # At the time limit a finished set still gets its one confirming look.
    if [ "$now" -ge "$deadline" ] && [ -n "$prev" ] && [ "$grace" = 0 ]; then grace=1; sleep "$poll"; continue; fi
    if [ "$now" -ge "$deadline" ]; then
      sg_ci_timeout_msg "$sha" "$tmo" "${nruns:-0}" "$pend"
      return 1
    fi
    sleep "$poll"
  done; }

# sg_ci_check <root> <branch>: 0 = gates.ci is off, or a CI receipt matches the tree <branch> would ship. Fails closed.
sg_ci_check(){ local root="$1" branch="$2" en tip ttree f t ts age sha
  en=$(sg_config_get "$root" '.gates.ci.enabled == true' 2>/dev/null) || en=true
  [ "$en" = true ] || return 0
  tip=$(git -C "$root" rev-parse --verify --quiet "$branch^{commit}" 2>/dev/null) || tip=""
  ttree=""; [ -z "$tip" ] || ttree=$(git -C "$root" rev-parse "$tip^{tree}" 2>/dev/null) || ttree=""
  [ -n "$ttree" ] || { echo "ship-gate: marker NOT written: cannot resolve '$branch' to check the CI receipt." >&2; return 1; }
  f=$(sg_ci_receipt_path "$root")
  t=""; ts=""; sha=""
  if [ -f "$f" ]; then
    t=$(jq -r 'if .conclusion == "success" then .tree // empty else empty end' "$f" 2>/dev/null) || t=""
    ts=$(jq -r '.ts // empty' "$f" 2>/dev/null) || ts=""; sha=$(jq -r '.sha // empty' "$f" 2>/dev/null) || sha=""
    case "$ts" in ''|*[!0-9]*) t="" ;; *) [ "${#ts}" -le 12 ] || t="" ;; esac
  fi
  if [ -n "$t" ]; then
    age=$(( $(date +%s) - 10#$ts ))
    if [ "$t" = "$ttree" ] && [ "$age" -ge -60 ] && [ "$age" -le 86400 ]; then return 0; fi
  fi
  printf 'ship-gate: marker NOT written: CI has not passed on what %s would ship (commit %s).%s\nNext step: push the branch with this exact content (bring it up to date with %s first, so the merge changes nothing), run "ship-gate.sh ci-wait . <that branch>", then merge and run write-marker again.\n' \
    "$branch" "$(printf '%.12s' "$tip")" "$( [ -n "$sha" ] && printf ' The last CI pass was for %.12s.' "$sha" )" "$branch" >&2
  return 1; }
