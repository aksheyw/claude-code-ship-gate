#!/usr/bin/env bash
set -euo pipefail
INPUT=$(cat)
# Extract the command, NON-FATALLY. Under `set -e`, a failing `jq` (non-JSON stdin)
# would abort the hook with a non-zero exit BEFORE any decision — and Claude treats a
# hook *error* as non-blocking, so the gated command would proceed (FAIL-OPEN). So we
# swallow jq failure and treat unparseable/empty stdin as "no command" => allow below.
# Safe: the JSON envelope is harness-controlled and the command is an opaque value, so
# malformed stdin is a broken-harness case — it cannot smuggle a real push (no reachable
# bypass). Denying here would only break the user's session on a harness glitch.
CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null) || CMD=""

# Phase 8: global config path. Env override is a hermetic-test seam + power-user knob, read from the
# hook's OWN environment (agent-proof: an agent cannot set/persist it mid-session). Default ~/.shipgate.json.
GCFG="${SHIPGATE_GLOBAL_CONFIG:-${HOME:+$HOME/.shipgate.json}}"

# --- O(n) cheap pre-filter (D2): a command with no `push` substring anywhere CANNOT be a
# git push, so bail before the jq config spawns AND before the O(n) tokenizer. bash glob
# `case` is a single O(n) scan with NO subprocess — it cannot be quadratic. This both closes
# the timeout-padding fail-open (a 100k command with no `push` exits here in microseconds)
# and avoids spawning jq for the overwhelmingly common non-push command. Placed FIRST (right
# after command extraction), before the repo check + enablement ladder + mainBranch/TTL config,
# so a non-push command does ZERO git/jq work.
#
# F1 (continuation-aware): a backslash-newline line continuation can split the word `push` itself
# (`git pu\<NL>sh` is `git push` to bash) — the RAW command then has NO literal `push` substring, so a
# naive *push* test would exit 0 (allow) BEFORE the awk gsub that folds continuations ever runs (fail-open).
#
# F-SG-2026-07-04 — this MUST stay O(n). The prior fix here folded continuations with a bash
# `${CMD//\<NL>/}` substitution, which is O(n^2) in bash 3.2 on the COUNT of `\<newline>` sequences: ~12k
# of them (~24KB) drove the WHOLE hook past its 15s timeout, which Claude treats as NON-BLOCKING = the very
# fail-open this pre-filter exists to close. So we do NOT fold here. Instead the fast-exit is refused for a
# command that could hide a split push: proceed if it literally contains `push`, OR contains a `\<newline>`
# continuation — in the latter case the O(n) C awk parser below folds correctly (its own gsub) and decides.
# A command with NEITHER cannot be a git push, so it exits. `case` glob is a single O(n) scan with no
# string-building and no subprocess — it cannot go quadratic (verified: 20k continuations in ~2ms vs ~85s
# for the old substitution). The awk stage re-derives its own buffer from $CMD, so this gate never alters
# downstream tokenization. (NL is a real newline via the $'\n' literal.)
_NL=$'\n'
case "$CMD" in
  *push*)       : ;;                      # literal push present => inspect (the awk parser decides precisely)
  *"\\${_NL}"*) : ;;                      # a line-continuation could hide `pu\<NL>sh` => cannot fast-exit
  *)            exit 0 ;;                  # neither => cannot be a git push => allow (backup)
esac

deny(){ jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'; exit 0; }

# --- Command-position-aware "is this a git push?" detection (O(n)).
# The old check grepped the WHOLE command for "git push", which (a) false-POSITIVES on
# the substring inside a quoted string (a commit message, an echo) and (b) false-NEGATIVES
# on "git -C <path> push" (no adjacent "git push"). Both are fixed here.
#
# A command is a git push when, in SOME command segment, the first word is `git`, then
# zero or more git GLOBAL options, then `push` as the next word. We split the command into
# segments and tokenize each, honoring single/double quotes so a separator or the word
# `push` INSIDE quotes never counts.
#
# WHY AWK: the previous bash implementation walked the string with ${s:i:1} inside a for
# loop. Indexed substring extraction in a loop is O(n^2) in bash — a 100k-char command took
# ~100s. The hook times out at 15s and Claude treats a hook TIMEOUT as NON-BLOCKING, so a
# padded command would evade the gate (FAIL-OPEN). awk processes input in C in a single
# O(n) pass. We pass $CMD on STDIN (not -v, which has backslash-escaping pitfalls) and set
# RS to a NUL-free control sentinel so awk reads the WHOLE input as ONE record — our state
# machine handles embedded newlines itself (an UNQUOTED newline is a segment separator; a
# QUOTED newline stays in the token). awk is POSIX-ubiquitous (macOS/Linux/WSL/git-bash).
# PORTABILITY: escapes use OCTAL (\001 sentinel, \047 single-quote) — \xNN hex escapes are a
# gawk/BWK extension that historical mawk (Debian/Ubuntu /usr/bin/awk) does NOT honor; octal
# is POSIX and works on gawk, mawk, and BWK awk alike.
#
# DEPENDENCY/FAIL-CLOSED: if awk is missing or errors, we DO NOT silently treat the command
# as "not a push" (that would be fail-OPEN). The pre-filter above already guarantees $CMD
# contains "push", so on awk failure we fall through to the (fail-CLOSED) downstream marker
# logic rather than allowing — i.e. "contains push, parse uncertain" => proceed to gate.

# _awk_is_push: O(n) single-pass tokenizer/segmenter. Reads $CMD on stdin (one record).
# Exit 0 if some segment is `git [globals...] push`; exit 1 otherwise.
# Semantics mirror the old bash code exactly:
#   - segment separators (UNQUOTED): ; & | newline  (& and | are the intentional safe
#     superset of && and ||).
#   - token separators (UNQUOTED): space and tab.
#   - quote chars (' ") are RETAINED in the token; inside a quote, separators/whitespace
#     and the word `push` do not split or terminate.
#   - QUOTE FLAVORS (parity must match bash so a quoted mention cannot leak as a real push):
#       * plain '...'  : backslash is LITERAL; the string ends at the next '.
#       * "..."        : backslash escapes the next char; \" does NOT close (quote stays open).
#       * $'...'       : bash ANSI-C quoting — backslash ESCAPES inside, so \' is a literal
#                        apostrophe that does NOT close; the string ends at the next UNescaped
#                        '. An odd number of \' flips quote parity in bash, so the machine must
#                        model it or a `commit -m $'it\'s'` + push leaks as ALLOW (fail-open).
#                        Modeled via the sqesc flag in the single-quote branch below.
#       * $"..."       : locale double-quote — behaves like "..."; handled by the "-branch
#                        (the bare $ is an ordinary in-token char; the following " opens it).
#   - token0 must be literally `git` (quoted "git" keeps quotes and won't match).
#   - skip globals: -C / -c / --git-dir / --work-tree / --namespace each consume the
#     FOLLOWING token (space-separated value form); any other -… token (incl. --foo=bar
#     and the =-forms like --git-dir=/p) skips itself only.
#   - the next token after the globals must be literally `push`.
_AWK_PROG='
# Tokens are stored as (start,len) indices into the char array ch[] — NEVER as accumulated
# strings. Accumulating a token via "tok = tok c" in the char loop is O(n^2) in BWK awk
# (each concat re-copies the growing string); a single giant filler token would reopen the
# timeout-padding fail-open. (start,len) bookkeeping is O(1) per char.
function reset_seg() { ntok = 0; ts = 0; tl = 0; started = 0 }
function end_tok() { if (started) { ntok++; tstart[ntok] = ts; tlen[ntok] = tl; started = 0 } }
# tokval(k): materialize token k from ch[]. ONLY call after length-gating (k is short),
# so we never build a huge string. O(len of token k).
function tokval(k,   s, p, e) { s = ""; p = tstart[k]; e = p + tlen[k] - 1; for (; p <= e; p++) s = s ch[p]; return s }
# tokeq(k, want): true iff token k equals literal `want`. Length-gate first (O(1)) so a
# giant token short-circuits without materialization.
function tokeq(k, want) { if (tlen[k] != length(want)) return 0; return tokval(k) == want }
# is_assign(k): true iff token k is a shell env-assignment prefix: a valid shell NAME
# (^[A-Za-z_][A-Za-z0-9_]*) immediately followed by the = sign. Scans ch[] directly from
# the token start — O(token length), no materialization of a huge token. A token with no =
# (e.g. a long filler) bails at the first non-name char, so the scan stays O(n) overall.
# NOTE: comments here avoid a literal single-quote on purpose — _AWK_PROG is a bash
# single-quoted string, so a stray apostrophe would terminate it and corrupt the program.
function is_assign(k,   p, e, first, ci, c2) {
  p = tstart[k]; e = p + tlen[k] - 1
  if (p > e) return 0                 # empty token cannot be an assignment
  for (ci = p; ci <= e; ci++) {
    c2 = ch[ci]
    if (c2 == "=") return (ci > p)    # = ends the name; assignment iff the name was non-empty
    first = (ci == p)
    if (first) {                      # first char: [A-Za-z_]
      if (!((c2 >= "A" && c2 <= "Z") || (c2 >= "a" && c2 <= "z") || c2 == "_")) return 0
    } else {                          # subsequent: [A-Za-z0-9_]
      if (!((c2 >= "A" && c2 <= "Z") || (c2 >= "a" && c2 <= "z") || (c2 >= "0" && c2 <= "9") || c2 == "_")) return 0
    }
  }
  return 0                            # reached end of token without an = sign => not an assignment
}
function seg_is_push(   j, cw) {
  # Skip leading env-assignment tokens (VAR=value ...). Each is a SINGLE token; do NOT
  # consume a following token. The first non-assignment token is the command word.
  cw = 1
  while (cw <= ntok && is_assign(cw)) cw++
  if (cw > ntok) return 0             # nothing but assignments => not a command
  if (!tokeq(cw, "git")) return 0     # command word must be literally git
  j = cw + 1
  while (j <= ntok) {
    # value-taking globals (space-separated value form): skip the option AND its value.
    if (tokeq(j, "-C") || tokeq(j, "-c") || tokeq(j, "--git-dir") || tokeq(j, "--work-tree") || tokeq(j, "--namespace")) { j += 2; continue }
    # any other option token (incl. --foo=bar and =-forms like --git-dir=/p): skip itself.
    # Only need the FIRST char — O(1), no materialization of a long flag value.
    if (tlen[j] >= 1 && ch[tstart[j]] == "-") { j += 1; continue }
    break
  }
  if (j <= ntok && tokeq(j, "push")) return 1
  return 0
}
# ---- v0.5.15 DIR MODE (awk -v mode=dir): which folder each push runs in (K1). ----
# With mode unset none of the d_ functions run and the program behaves exactly as before. In dir mode the scan does
# not stop at the first push. END prints, for the commands up to the LAST push: CD<TAB>path, PUSH<TAB>C1<US>C2...
# (the push -C values, US = octal 037), or one BAD<TAB>reason<TAB>given line when the folder cannot be known.
# Nothing is printed when the command has no push. A BAD shape after the last push changes nothing.
function d_pre(k, want,   L2, p) {
  L2 = length(want); if (tlen[k] < L2) return 0
  for (p = 0; p < L2; p++) if (ch[tstart[k] + p] != substr(want, p + 1, 1)) return 0
  return 1
}
# d_show(k): token k as typed, cut to 200 characters, with tab, newline and US made harmless (for the deny text).
function d_show(k,   s, p, e, c) {
  s = ""; p = tstart[k]; e = p + tlen[k] - 1; if (e > p + 199) e = p + 199
  for (; p <= e; p++) { c = ch[p]; if (c == "\t" || c == "\n" || c == "\037") c = "?"; s = s c }
  if (tlen[k] > 200) s = s "..."
  return s
}
# d_bad: keep the FIRST reason and how many pushes came before it. It only matters if a push comes at or after it.
function d_bad(reason, k) { if (d_badr == "") { d_badr = reason; d_badp = d_npush; d_badg = (k > 0 ? d_show(k) : "") } }
# ponytail: at most 64 cd/-C/push steps; the 65th is a BAD at once, before any more string building (a 2 MB command
# of -C pairs took 7 s when the cap ran at the end; a hook that times out ALLOWS the push). Raise it only if a real
# command needs more.
function d_ev(s) { d_nev++; d_n++; if (d_n > 64) d_bad("too many cd or -C steps", 0); if (d_nev <= 65) d_evs[d_nev] = s }
# d_unq(k): the path token k means, quotes removed the way bash removes them. Sets d_ub (reason) when it cannot
# be known without running the shell: any dollar sign or backtick (a variable, $(...), ANSI-C quoting), a ~user
# form, a tab, newline or US in the result. Length-gated FIRST, so the string building below stays O(1024).
function d_unq(k,   p, e, c, q, s, h) {
  d_ub = ""
  if (tlen[k] > 1024) { d_ub = "the path is longer than 1024 characters"; return "" }
  p = tstart[k]; e = p + tlen[k] - 1; s = ""; q = ""
  for (; p <= e; p++) {
    c = ch[p]
    if (c == "$" || c == "`") { d_ub = "the path holds a dollar sign or a backtick"; return "" }
    if (q == "\047") { if (c == "\047") q = ""; else s = s c; continue }
    if (q == "\"") {
      if (c == "\\" && p < e && (ch[p + 1] == "\"" || ch[p + 1] == "\\")) { p++; s = s ch[p]; continue }
      if (c == "\"") q = ""; else s = s c
      continue
    }
    if (c == "\\") { if (p < e) { p++; s = s ch[p] }; continue }
    if (c == "\047" || c == "\"") { q = c; continue }
    s = s c
  }
  if (index(s, "\t") || index(s, "\n") || index(s, "\037")) { d_ub = "the path holds a tab, a newline or a control character"; return "" }
  if (ch[tstart[k]] == "~") {           # an UNQUOTED leading tilde: bash expands ~ and ~/x to HOME
    h = ENVIRON["HOME"]
    if (h == "") { d_ub = "the path starts with ~ and HOME is not set"; return "" }
    if (s == "~") s = h
    else if (substr(s, 1, 2) == "~/") s = h substr(s, 2)
    else { d_ub = "the path is a ~user form"; return "" }
  }
  return s
}
# d_sep: one unquoted separator in dir mode. && and || are read as ONE separator (i advances past the second char).
# An ampersand next to < or > is a redirection (2>&1), not a background job.
function d_sep(c, i, n,   kind, e2) {
  if (c == "&") {
    if (i < n && ch[i + 1] == "&") { kind = "and"; i++ }
    else if ((i > 1 && (ch[i - 1] == ">" || ch[i - 1] == "<")) || (i < n && ch[i + 1] == ">")) kind = "redir"
    else kind = "bg"
  } else if (c == "|") {
    if (i < n && ch[i + 1] == "|") { kind = "or"; i++ } else kind = "pipe"
  } else if (c == ";") {
    if (i < n && ch[i + 1] == ";") kind = "other"; else kind = "semi"
  } else if (c == "\n") kind = "nl"
  else { kind = "paren"; d_paren = 1 }
  # A newline right after && || or | (an empty segment) continues the same list in bash: not a separator (round 4).
  if (kind == "nl" && ntok == 0 && (d_prev == "and" || d_prev == "or" || d_prev == "pipe")) return i
  e2 = (ntok == 0)
  d_seg(kind)
  # A background & matters only when a push comes after it, or when it ends the list holding a push (round 5).
  if (kind == "bg") { d_bgpend = 1; if (d_lpush) d_bgbad = 1 }
  reset_seg()
  d_prev = kind
  # And-or list bookkeeping (round 3). A list ends at ; newline & ( ). d_lnf: the next segment is NOT the first of its
  # list. d_lor: an || came earlier in this list. d_cdcond: a cd that is not first in its list is still followed only
  # by &&; the first other separator ends that chain, and a push after it may run where the cd never happened.
  if (kind == "semi" || kind == "nl" || kind == "bg" || kind == "other" || kind == "paren") { d_lnf = 0; d_lor = 0; d_lpush = 0 }
  else { if (!e2) d_lnf = 1; if (kind == "or") d_lor = 1 }
  if (d_cdcond && kind != "and") { d_cdcond = 0; d_cdbroken = 1 }
  return i
}
function d_kw(w) {
  return (w == "if" || w == "then" || w == "else" || w == "elif" || w == "do" || w == "while" || w == "until" || w == "!" || w == "{" || w == "command" || w == "exec" || w == "time" || w == "nohup")
}
# d_seg(endk): one finished segment; endk is the separator that ended it ("end" at the end of the command).
# d_asg(k, name): token k assigns name (name= or name+=), also as a quoted export/declare argument ("HOME=x").
function d_asg(k, name,   p, e, L2, i2) {
  p = tstart[k]; e = p + tlen[k] - 1
  if (ch[p] == "\047" || ch[p] == "\"") p++
  L2 = length(name); if (p + L2 > e) return 0
  for (i2 = 0; i2 < L2; i2++) if (ch[p + i2] != substr(name, i2 + 1, 1)) return 0
  if (ch[p + L2] == "=") return 1
  return (ch[p + L2] == "+" && p + L2 + 1 <= e && ch[p + L2 + 1] == "=")
}
# d_word(k): token k with quotes and escapes removed, for a short token only ("" when it cannot be known).
function d_word(k,   u) { if (tlen[k] > 16) return ""; u = d_unq(k); if (d_ub != "") return ""; return u }
function d_seg(endk,   cw, j, k, v, w, u, list, nc) {
  if (ntok == 0) return
  for (k = 1; k <= ntok; k++) {   # O(1) per token: a prefix test, never a full materialization
    if (d_pre(k, "GIT_DIR=") || d_pre(k, "GIT_WORK_TREE=")) d_bad("GIT_DIR or GIT_WORK_TREE is set", k)
    else if (tokeq(k, "--git-dir") || tokeq(k, "--work-tree") || d_pre(k, "--git-dir=") || d_pre(k, "--work-tree=")) d_bad("--git-dir or --work-tree is used", k)
    else if ((d_asg(k, "HOME") || d_asg(k, "CDPATH")) && !d_hasg) { d_hasg = 1; d_hasgp = d_npush; d_hasgk = d_show(k) }   # judged in d_end
  }
  cw = 1
  while (cw <= ntok && is_assign(cw)) cw++
  if (cw > ntok) return
  w = (tlen[cw] <= 16) ? tokval(cw) : ""
  u = d_word(cw)                     # "cd", \cd and c\d still run the cd builtin
  if (u != w && (u == "cd" || u == "pushd" || u == "popd" || u == "builtin" || u == "command")) { d_bad("a quoted or escaped cd, pushd, popd, builtin or command", cw); return }
  if (w == "pushd" || w == "popd" || w == "builtin") { d_bad("pushd, popd or builtin changes the folder", cw); return }
  if (d_kw(w) && cw < ntok) {
    v = d_word(cw + 1)
    if (v == "cd" || v == "pushd" || v == "popd" || v == "builtin") { d_bad("a cd behind a shell keyword or wrapper", cw + 1); return }
  }
  if (w == "cd") {
    d_cdseen = 1
    if (d_n >= 64) { d_bad("too many cd or -C steps", cw); return }
    # A cd counts only if it surely ran: first in its list, or later in the same list as the push with only && before the
    # push and no || before the cd (round 3). Anything else is a BAD once a push follows.
    if (d_lnf) {
      if (d_lor) { d_bad("the cd may be skipped: an || comes before it", cw); return }
      d_cdcond = 1
    }
    # A cd after a pipe or || may not run, or runs in a subshell. A cd not followed by &&, ; or a newline runs the
    # next command elsewhere (|| | &). Parentheses are reported by the paren rule in d_end.
    if (!(d_prev == "" || d_prev == "and" || d_prev == "semi" || d_prev == "nl" || d_prev == "bg" || d_prev == "paren")) { d_bad("the cd comes after a pipe or ||", cw); return }
    if (!(endk == "and" || endk == "semi" || endk == "nl" || endk == "paren")) { d_bad("the cd is not followed by &&, ; or a newline", cw); return }
    if (ntok - cw >= 2) { d_bad("the cd has more than one argument", cw + 1); return }
    if (ntok == cw) {
      v = ENVIRON["HOME"]; if (v == "") { d_bad("a bare cd and HOME is not set", cw); return }
      d_ev("CD\t" v); return
    }
    if (ch[tstart[cw + 1]] == "-") { d_bad("the cd has an option", cw + 1); return }
    v = d_unq(cw + 1); if (d_ub != "") { d_bad(d_ub, cw + 1); return }
    # With CDPATH set, bash looks a relative path up in CDPATH first (not for /, ./, ../, . or ..).
    if (ENVIRON["CDPATH"] != "" && v != "" && v != "." && v != ".." && v !~ /^(\/|\.\/|\.\.\/)/) { d_bad("CDPATH is set and the cd path is relative", cw + 1); return }
    d_ev("CD\t" v); return
  }
  if (seg_is_push()) {
    # A lone & after the cd (cd x && build & git push) runs the cd in a background subshell: the push does not move.
    if (d_bgcd) d_bad("a command between the cd and the push runs in the background", 0)
    if (d_cdbroken) d_bad("an earlier cd may have been skipped", 0)
    if (d_bgpend) d_bgbad = 1
    d_lpush = 1
    list = ""; nc = 0; j = cw + 1
    while (j <= ntok) {                # the same walk as seg_is_push, collecting the -C values in order
      if (tokeq(j, "-C")) {
        if (j < ntok) {
          if (d_n + nc >= 64) { d_bad("too many cd or -C steps", j + 1); d_npush++; return }
          if (ch[tstart[j + 1]] == "~") d_tpush = 1
          d_anyC = 1; v = d_unq(j + 1); if (d_ub != "") { d_bad(d_ub, j + 1); d_npush++; return }; list = list (nc ? "\037" : "") v; nc++ }
        j += 2; continue
      }
      if (tokeq(j, "-c") || tokeq(j, "--git-dir") || tokeq(j, "--work-tree") || tokeq(j, "--namespace")) { j += 2; continue }
      if (tlen[j] >= 1 && ch[tstart[j]] == "-") { j += 1; continue }
      break
    }
    d_n += nc
    if (d_cdseen) d_cdpush = 1
    d_ev("PUSH\t" list)
    d_npush++; d_lastev = d_nev; d_nlast = d_n
    return
  }
  if (endk == "bg" && d_cdseen) d_bgcd = 1
}
function d_end(   k) {
  if (d_npush == 0) return
  if (d_badr != "" && d_npush > d_badp) { print "BAD\t" d_badr "\t" d_badg; return }
  if (d_paren && d_cdpush) { print "BAD\tparentheses around a cd make its scope unclear\t"; return }
  if (d_bgbad && d_cdpush) { print "BAD\ta background job (&) in a command with a cd\t"; return }
  if (d_hd && (d_cdseen || d_anyC)) { print "BAD\ta here-document (<<) in a command with a cd or -C\t"; return }
  # HOME or CDPATH text matters only when a cd, or a ~ path, can read it (round 3: printf HOME=x && git push is fine).
  if (d_hasg && d_npush > d_hasgp && (d_cdpush || d_tpush)) { print "BAD\tHOME or CDPATH is changed before the push\t" d_hasgk; return }
  for (k = 1; k <= d_lastev; k++) print d_evs[k]
}
# scan(s): O(n) single-pass tokenizer/segmenter over the WHOLE reconstructed command buffer
# s. Sets the global `found` to 1 if some segment is `git [globals...] push`. Returns early
# once found. Pulled into a function (was inline in the main rule) because F3 moves the scan
# to END over a reconstructed buffer rather than over a single RS-delimited record.
#
# PERF: split the buffer into a per-character array ONCE (split is O(n)), then index the
# array (O(1) per access). We must NOT call substr(s,i,1) inside the loop — in BWK awk
# (macOS /usr/bin/awk) substr re-walks from the start each call, which is O(n^2). split is
# linear, and we track token boundaries (not strings) so the whole pass is O(n).
function scan(s,   q, esc, sqesc, n, i, c) {
  q = ""          # current open quote char ("" = none; "\047" = single; "\"" = double)
  esc = 0         # escaped flag: previous char was an active backslash escape
  sqesc = 0       # 1 iff the open single-quote was opened via dollar+\047 (bash ANSI-C
                  # quoting, which HONORS backslash escapes); 0 for a PLAIN single-quote
                  # (backslash literal). NOTE: comments here must NOT contain a literal
                  # single-quote char — _AWK_PROG is a bash single-quoted string; a stray
                  # one would terminate it. Use the word or \047 instead.
  reset_seg()
  n = split(s, ch, "")
  for (i = 1; i <= n; i++) {
    c = ch[i]
    # Backslash-escape parity (mirror bash). When set, THIS char is an ordinary in-token
    # char with NO special role (not quote/separator/whitespace); clear the flag. The
    # backslash that set it was itself an in-token char (handled below where esc is SET),
    # so the token is already started — just extend it.
    if (esc) {
      tl++                         # token already started by the backslash; extend it
      esc = 0
    } else if (q == "\047") {      # \047 = single quote (octal, POSIX).
      # PLAIN single-quote (sqesc==0): backslash is LITERAL; only \047 closes.
      # ANSI-C dollar+\047 (sqesc==1): backslash ESCAPES the next char (so a \047 right after
      #   a backslash does NOT close, mirroring bash); an UNescaped \047 closes and clears
      #   sqesc. (No literal single-quote in these comments on purpose — see note above.)
      tl++
      if (sqesc && c == "\\") esc = 1             # ANSI-C: backslash escapes next; \\047 stays in-token
      else if (c == "\047") { q = ""; sqesc = 0 } # unescaped \047 closes (both plain and ANSI-C)
    } else if (q == "\"") {        # double quote: backslash escapes next; " closes; else in-token
      tl++
      if (c == "\\") esc = 1       # \\ literal, \" does NOT close — keeps quote parity
      else if (c == "\"") q = ""
    } else if (c == "\\") {        # unquoted backslash: escapes next char (\;, \ , \" are literal)
      if (!started) { ts = i; tl = 0; started = 1 }
      tl++
      esc = 1
    } else if (c == "$" && i < n && ch[i+1] == "\047") {  # unquoted dollar+\047 : ANSI-C string.
      # O(1) lookahead (ch[i+1], guarded by i<n so no out-of-bounds; an out-of-range index
      # would just read empty and not match). Consume BOTH the dollar and the opening \047 as
      # in-token chars, then enter single-quote state with escapes HONORED (sqesc=1). i++ steps
      # past the \047. dollar+doublequote (locale string) is NOT matched here: a bare dollar
      # falls through to the ordinary-in-token case and the following doublequote opens a
      # normal double-quote via the branch above — so dollar+doublequote stays correct.
      if (!started) { ts = i; tl = 0; started = 1 }
      tl++          # the dollar
      tl++          # the opening \047 (we consume i+1 here)
      i++           # advance past the \047 so the loop does not re-read it
      q = "\047"
      sqesc = 1
    } else if (c == "\047" || c == "\"") {   # unquoted quote: open quote, char is in-token
      q = c
      if (!started) { ts = i; tl = 0; started = 1 }
      tl++
    } else if (c == ";" || c == "&" || c == "|" || c == "\n" || c == "(" || c == ")") {
      # unquoted segment separator. ( and ) are shell metacharacters that ALWAYS separate
      # commands (subshell grouping), so `(git push)` / `(cd x && git push)` end a segment at
      # the paren — without this, `push` glued to `)` (token `push)` != `push`) and the gate
      # missed (fail-open). A QUOTED paren never reaches here (it is consumed by the quote
      # branches above), so `echo "(git push)"` stays a single echo segment (no false positive).
      end_tok()
      if (mode == "dir") { i = d_sep(c, i, n); continue }   # v0.5.15: dir mode reads every segment
      if (seg_is_push()) { found = 1; return }
      reset_seg()
    } else if (c == " " || c == "\t") {       # unquoted token separator
      end_tok()
    } else if (mode == "dir" && c == "#" && !started) {   # v0.5.15 round 5: a # starting a word is a comment
      while (i < n && ch[i + 1] != "\n") i++
    } else {                       # ordinary in-token char (incl. any control byte such as
      if (!started) { ts = i; tl = 0; started = 1 }   # 0x01 SOH — see F3 below; it does not
      tl++                                            # split, it is just token data)
      if (mode == "dir" && c == "<" && i < n && ch[i + 1] == "<" && ch[i + 2] != "<" && (i == 1 || ch[i - 1] != "<")) d_hd = 1   # not <<<   # v0.5.15: an unquoted here-document
    }
  }
  # A trailing backslash at end-of-input leaves esc=1 with no next char: the backslash was
  # already counted as an in-token char above, so the token simply ends below. No crash.
  end_tok()
  if (mode == "dir") { d_seg("end"); return }
  if (seg_is_push()) found = 1
}
{
  # F3 FIX — read the ENTIRE stdin as ONE buffer regardless of content. The old code set
  # RS="\001" assuming 0x01 never appears in a command; false — a SOH can ride through the JSON
  # envelope as a literal byte and SPLIT the single record into many, resetting quote state
  # mid-string (parity scramble => fail-open). Here RS is the DEFAULT (newline): each input
  # line is a record, and we reconstruct the original command by re-joining records with "\n"
  # (NR>1 ? "\n" : "" puts the separators back exactly). Any control byte (incl. 0x01) is now
  # ordinary record DATA and reaches the state machine as an in-token char; real embedded
  # newlines are restored and the state machine still treats an UNQUOTED one as a separator.
  buf = buf (NR > 1 ? "\n" : "") $0
}
END {
  # F1 FIX — remove backslash-newline LINE CONTINUATIONS before tokenizing. In bash a
  # backslash immediately followed by a newline is removed and the surrounding text joined
  # (`git \<NL>push` == `git push`; `gi\<NL>t push` == `git push`). Doing this string-level on
  # the whole buffer mirrors bash and is the single place the join can happen. SAFE inside
  # single-quotes (where bash keeps \<NL> literal): removal only SHORTENS inert quoted DATA —
  # the single-quote bytes (0x27) are never a backslash or newline, so quote boundaries are
  # untouched; it cannot forge or hide an unquoted push. O(n): one linear gsub pass.
  gsub(/\\\n/, "", buf)
  scan(buf)
  if (mode == "dir") { d_end(); exit 0 }
  exit (found ? 0 : 1)
}
'

# --- v0.5.15 (K1): judge the repo being PUSHED, not the session folder.
# Before this, REPO_ROOT and the current branch came from the hook's own folder, so 'git -C X push' and
# 'cd X && git push' were judged against the session's repo: a gated repo pushed from an ungated folder was ALLOWED,
# and a feature-branch push of another repo from a session on main was DENIED (PROBE.md, 2026-12-05).
# Base folder: the JSON .cwd when it is an absolute path to an existing folder (Claude Code sets it to the folder
# after Claude's cd), else the hook's own folder (the old behaviour). The awk parser above, in dir mode, lists each
# cd and each push's -C values with the SAME tokenizer that decides "is this a push". Every push must run in an
# existing folder, and all pushes in one command must land in one repo.
_TAB=$'\t'
_jcwd=$(printf '%s' "$INPUT" | jq -r 'if (.cwd|type) == "string" then .cwd else "" end' 2>/dev/null) || _jcwd=""
_BASE=""
if [ "${_jcwd#/}" != "$_jcwd" ] && [ -d "$_jcwd" ]; then _BASE=$_jcwd; fi
if [ -z "$_BASE" ]; then _BASE=$(pwd 2>/dev/null) || _BASE=""; fi
# The two machine-wide escapes (SHIPGATE_DISABLE, global enabled:false) still win over the target denies below:
# a push whose repo cannot be named must not make the kill switch useless.
_machine_off(){
  if printf '%s' "${SHIPGATE_DISABLE:-}" | grep -qiE '^(1|true|yes|on)$'; then return 0; fi
  if [ -n "$GCFG" ] && [ -f "$GCFG" ]; then
    if [ "$(jq -r 'if .enabled == false then "false" else "x" end' "$GCFG" 2>/dev/null || echo x)" = "false" ]; then return 0; fi
  fi
  return 1; }
_tgt_deny(){ if _machine_off; then exit 0; fi; deny "$1"; }
# _join BASE PATH: an absolute PATH replaces BASE, a relative one is appended, an empty one changes nothing.
_join(){ case "$2" in '') _J=$1 ;; /*) _J=$2 ;; *) _J="${1%/}/$2" ;; esac; }
# Size gate (round 3). The parser reads about 1.3 microseconds per byte with macOS awk: a 2 MB command took ~3 s per
# pass, and the hook runs up to three passes. A hook that times out (15 s) ALLOWS the push. So a command over 200 KB
# (the limit the destination check below already uses) is denied before any pass, but only when it holds a cd word or
# -C text (round 5): a plain push keeps main's behaviour (one parser pass, then the later 200 KB check).
_cmd_bytes(){ local LC_ALL=C; printf '%s' "${#CMD}"; }
# A cd word: cd at the start, or right after a space, tab, newline, ; & | ( or a quote/escape character (round 6: the
# earlier bracket glob had an escaped ] and never matched a cd after a separator). Matching too much only gates earlier.
case "$CMD" in
  cd*|*" cd"*|*"${_TAB}cd"*|*"${_NL}cd"*|*";cd"*|*"&cd"*|*"|cd"*|*"(cd"*|*'"cd'*|*"'cd"*|*'\cd'*|*'`cd'*|*-C*)
    _TB=$(_cmd_bytes 2>/dev/null) || _TB=""
    case "$_TB" in ''|*[!0-9]*) _TB=999999999 ;; esac
    if [ "$_TB" -gt 200000 ]; then
      _tgt_deny "ship-gate: cannot tell which repo this push goes to (the command is too long to read in time: over 200 KB). Session folder: ${_BASE}. Target given: (none). Next step: run the push as its own short command."
    fi ;;
esac
# The parser failing (awk missing or erroring) is a deny: falling back to the session folder judged the wrong repo.
_TGT_OUT=""
if _o=$(printf '%s' "$CMD" | awk -v mode=dir "$_AWK_PROG" 2>/dev/null); then _TGT_OUT=$_o
else _tgt_deny "ship-gate: cannot tell which repo this push goes to (the command parser failed). Session folder: ${_BASE}. Target given: (none). Run it as \`git -C <repo path> push ...\` or \`cd <repo path> && git push ...\` with a plain path."; fi
_TGT_SEEN=0; _TOP1=""; _PUSHDIR=""
if [ -n "$_TGT_OUT" ]; then
  _dir=$_BASE
  set -f; _OIFS_T=$IFS; IFS=$'\n'
  for _l in $_TGT_OUT; do
    case "$_l" in
      "BAD$_TAB"*)
        _r=${_l#"BAD$_TAB"}; _given=${_r#*"$_TAB"}; _r=${_r%%"$_TAB"*}
        _tgt_deny "ship-gate: cannot tell which repo this push goes to (${_r}). Session folder: ${_BASE}. Target given: ${_given:-(none)}. Run it as \`git -C <repo path> push ...\` or \`cd <repo path> && git push ...\` with a plain path." ;;
      "CD$_TAB"*)
        _join "$_dir" "${_l#"CD$_TAB"}"
        # Resolve the way the shell's cd does (logical: x/.. drops x). A cd the hook cannot do (missing folder, no
        # permission) is denied: with ; after it, bash would run the push in the folder before it.
        if _o=$(CDPATH= cd -- "$_J" 2>/dev/null && pwd); then [ -z "$_o" ] || _J=$_o
        else _tgt_deny "ship-gate: cannot enter the folder a cd in this command goes to: ${_J}. Session folder: ${_BASE}. Next step: check the path and its permissions, then run the push again."; fi
        _dir=$_J ;;
      "PUSH$_TAB"*)
        _d=$_dir; _cs=${_l#"PUSH$_TAB"}
        if [ -n "$_cs" ]; then IFS=$'\037'; for _c in $_cs; do _join "$_d" "$_c"; _d=$_J; done; IFS=$'\n'; fi
        [ -d "$_d" ] || _tgt_deny "ship-gate: the folder this push runs in does not exist: ${_d}. Session folder: ${_BASE}. Next step: check the path, then run the push again."
        ( cd -- "$_d" ) 2>/dev/null || _tgt_deny "ship-gate: cannot enter the folder this push runs in: ${_d}. Session folder: ${_BASE}. Next step: check the path and its permissions, then run the push again."
        _top=$(git -C "$_d" rev-parse --show-toplevel 2>/dev/null) || _top=""
        # A git folder with no work tree (inside .git, or a bare repo) is a repo whose settings cannot be read: deny.
        # Only a folder where --git-dir itself fails is "not a repo".
        if [ -z "$_top" ] && git -C "$_d" rev-parse --git-dir >/dev/null 2>&1; then
          _tgt_deny "ship-gate: cannot tell which repo this push goes to (the folder is a git folder with no work tree: inside .git, or a bare repo). Session folder: ${_BASE}. Target given: ${_d}. Run it as \`git -C <repo path> push ...\` or \`cd <repo path> && git push ...\` with a plain path."
        fi
        if [ "$_TGT_SEEN" = 0 ]; then _TGT_SEEN=1; _TOP1=$_top; _PUSHDIR=$_d
        elif [ "$_top" != "$_TOP1" ]; then
          _tgt_deny "ship-gate: this command pushes from more than one repo (${_TOP1:-a folder that is not a repo} and ${_top:-a folder that is not a repo}). The gate checks one repo per push. Next step: run each push as its own command."
        fi ;;
    esac
  done
  IFS=$_OIFS_T; set +f
fi


# --- Self-contained config resolution: read .shipgate.json directly.
# Precedence: .shipgate.json → env var → built-in default.
# If .shipgate.json is absent or invalid JSON, fall through to env/default without crashing.
# v0.5.15: the repo is the one the push runs in (above), else the base folder. All later git calls use -C "$REPO_ROOT".
if [ "$_TGT_SEEN" = 1 ]; then REPO_ROOT=$_TOP1; else REPO_ROOT=$(git -C "${_BASE:-.}" rev-parse --show-toplevel 2>/dev/null || echo ""); _PUSHDIR=${_BASE:-$PWD}; fi
CFG="${REPO_ROOT:+$REPO_ROOT/.shipgate.json}"
cfg_get(){
  [ -n "$REPO_ROOT" ] || { echo ""; return 0; }
  [ -f "$CFG" ] || { echo ""; return 0; }
  jq empty "$CFG" 2>/dev/null || { echo ""; return 0; }
  jq -r "$1 // empty" "$CFG" 2>/dev/null || echo ""
}

# --- OPT-IN GATE (Task 7.1): the hook guards a repo ONLY if it has opted in.
# A repo is gated iff .shipgate.json exists at the repo root AND its top-level
# "enabled" is not literally false. No repo root or no .shipgate.json => the repo
# has not adopted ship-gate => ALLOW (exit 0). "enabled":false => opted out => ALLOW
# (the file is kept for /shipgate's use; enforcement is paused).
#
# This is the ONE place where "allow" is the safe default: a repo that never adopted
# ship-gate must not be gated. Everything past this point is fail-CLOSED.
#
# CRITICAL: read .enabled WITHOUT jq's `//` operator. `//` treats BOTH false and null
# as "absent", so `.enabled // true` would yield "true" for {"enabled":false} — a
# fail-OPEN bug. Opt out ONLY for a real JSON boolean false. `jq -r .enabled` renders
# BOTH boolean false AND the STRING "false" as bare `false`, so a string "false" (a
# malformed config — schema says boolean) would silently un-gate; wrong direction for a
# security gate. The `if .enabled == false` test matches ONLY the boolean, so string
# "false", true, null, absent, and invalid JSON all yield "x" => gated (fail-closed).
[ -n "$REPO_ROOT" ] || exit 0
# Ladder step 2 (P8): session kill-switch, agent-proof (read from the hook's own env). Checked BEFORE
# any config-file read so it is the unbrickable escape even if a config file is malformed.
if printf '%s' "${SHIPGATE_DISABLE:-}" | grep -qiE '^(1|true|yes|on)$'; then exit 0; fi
# Ladder step 3 (P8): global ~/.shipgate.json enabled:false = unconditional machine-wide kill.
# Only a REAL JSON boolean false kills (string "false"/null/absent/malformed never silently disables).
if [ -n "$GCFG" ] && [ -f "$GCFG" ]; then
  _g_enabled=$(jq -r 'if .enabled == false then "false" else "x" end' "$GCFG" 2>/dev/null || echo x)
  [ "$_g_enabled" = "false" ] && exit 0
fi
# Ladder step 4 (P8): persistent per-repo opt-out via /shipgate off. Use --git-common-dir so it works in
# linked worktrees (where $REPO_ROOT/.git is a FILE, not a dir).
# Resolve via -C "$REPO_ROOT" so a relative result (".git") is relative to the repo root, not the hook
# CWD. From a repo SUBDIR a bare `git rev-parse --git-common-dir` returns "../.git"; joining that to the
# absolute $REPO_ROOT gave "$REPO_ROOT/../.git" (the PARENT dir) and the sentinel was missed (verified).
_GCDIR=$(git -C "$REPO_ROOT" rev-parse --git-common-dir 2>/dev/null || echo "")
if [ -n "$_GCDIR" ]; then
  case "$_GCDIR" in /*) : ;; *) _GCDIR="$REPO_ROOT/$_GCDIR" ;; esac   # relative => anchor to repo root
  [ -f "$_GCDIR/shipgate/disabled" ] && exit 0
fi
# Ladder steps 5+6 (P8). Per-repo file present: enabled:false => allow, else GATED (incl. malformed
# => fail-closed). Per-repo file ABSENT: consult the global defaultEnabled (only a real boolean true
# turns on default-on); absent/false/non-bool => opt-in => allow. Malformed GLOBAL handled in A5.
if [ -f "$CFG" ]; then
  _enabled=$(jq -r 'if .enabled == false then "false" else "x" end' "$CFG" 2>/dev/null || echo x)
  [ "$_enabled" = "false" ] && exit 0
  # present and not opted out => GATED (fall through)
else
  if [ -n "$GCFG" ] && [ -f "$GCFG" ]; then
    # An unreadable / non-JSON / non-object global config is a LOUD, escapable failure — never a silent
    # opt-in (which would silently drop default-on protection). Each case gets an ACCURATE fix message;
    # SHIPGATE_DISABLE (checked above) escapes all of them.
    if [ ! -r "$GCFG" ]; then
      jq -n --arg r "ship-gate: ${GCFG} is not readable (check file permissions), or set SHIPGATE_DISABLE=1 to bypass." \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
      exit 0
    fi
    if ! jq empty "$GCFG" 2>/dev/null; then
      jq -n --arg r "ship-gate: ${GCFG} is not valid JSON. Fix it, or set SHIPGATE_DISABLE=1 to bypass." \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
      exit 0
    fi
    if ! jq -e 'type == "object"' "$GCFG" >/dev/null 2>&1; then
      jq -n --arg r "ship-gate: ${GCFG} must be a JSON object (e.g. {\"defaultEnabled\":true}). Fix it, or set SHIPGATE_DISABLE=1 to bypass." \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
      exit 0
    fi
    _default=$(jq -r 'if .defaultEnabled == true then "true" else "x" end' "$GCFG" 2>/dev/null || echo x)
    [ "$_default" = "true" ] || exit 0
  else
    exit 0
  fi
fi

# Protected-branch SET resolution (mirrors the runner's sg_protected_branches in lib/config; the hook is
# self-contained so the logic is replicated inline). Ladder, first match wins: per-repo .mainBranch ->
# global .mainBranch -> $SHIPGATE_MAIN_BRANCH -> origin/HEAD (symbolic-ref, robust when unset) ->
# {main master}. Emits one branch per line.
_resolve_protected(){
  local m="" d
  # Only a NON-EMPTY STRING mainBranch is honored. null / number / array / bool / "" / a malformed file
  # all yield empty => fall through to the next rung (fail-closed: gate the real branch, never a fictional
  # one). The `|| true` keeps a malformed-file jq failure from aborting the hook under set -e (=fail-open).
  [ -f "$CFG" ] && m=$(jq -r 'if (.mainBranch|type)=="string" and (.mainBranch|length)>0 then .mainBranch else empty end' "$CFG" 2>/dev/null || true)
  if [ -z "$m" ] && [ -n "$GCFG" ] && [ -f "$GCFG" ]; then
    m=$(jq -r 'if (.mainBranch|type)=="string" and (.mainBranch|length)>0 then .mainBranch else empty end' "$GCFG" 2>/dev/null || true)
  fi
  [ -z "$m" ] && m="${SHIPGATE_MAIN_BRANCH:-}"
  if [ -n "$m" ]; then printf '%s\n' "$m"; return; fi
  d=$(git -C "$REPO_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo ""); d="${d#origin/}"
  [ -n "$d" ] && { printf '%s\n' "$d"; return; }
  printf 'main\nmaster\n'
}
# ERE-escape a literal branch name so it is matched as a fixed token in the refspec grep (P8-6: git
# allows . | ( ) + { } in branch names; unescaped they are regex metacharacters => mis-match or grep error).
# (] } - are intentionally NOT escaped: outside a bracket expression they are ERE literals, and esc is
# interpolated between a closed [..] class and a (..) group here, so they never gain metachar status — verified on BSD+GNU grep.)
_ere_escape(){ printf '%s' "$1" | sed 's/[.[\(*^$+?{|)]/\\&/g'; }
_t=$(cfg_get '.markerTtlSeconds')

# Validate TTL is a positive integer; fall back to 900 if not.
if printf '%s' "${_t:-}" | grep -qE '^[1-9][0-9]*$'; then
  TTL="${_t}"
else
  TTL="${SHIPGATE_TTL:-900}"
fi
# Ensure SHIPGATE_TTL env override is also validated if _t was absent
if [ -z "${_t:-}" ] && [ -n "${SHIPGATE_TTL:-}" ]; then
  if printf '%s' "$SHIPGATE_TTL" | grep -qE '^[1-9][0-9]*$'; then
    TTL="$SHIPGATE_TTL"
  else
    TTL="900"
  fi
fi



# is_git_push -> exit 0 if $CMD contains a git push in any command segment.
# Fail-closed on awk error/absence: $CMD is already known to contain "push" (pre-filter),
# so an uncertain parse must NOT allow — return 0 ("treat as push") to reach the downstream
# fail-closed marker check rather than skipping the gate.
is_git_push(){
  local rc
  # DEFAULT RS (newline): each input line is a record; _AWK_PROG's main rule re-joins records
  # with "\n" into one buffer and the END block runs the F1 gsub + scan over it. (Was
  # RS="\001" — removed in the F3 fix: a SOH byte could appear in the command and split the
  # record, scrambling quote parity = fail-open. See _AWK_PROG main-rule/END comments.)
  printf '%s' "$CMD" | awk "$_AWK_PROG"
  rc=$?
  case "$rc" in
    0) return 0 ;;   # awk found a push segment
    1) return 1 ;;   # awk ran cleanly and found none
    *) return 0 ;;   # awk missing/errored (rc 127/2/…): parse uncertain => fail-closed (gate it)
  esac
}

# Only act on git push
is_git_push || exit 0

# Resolve the push TARGET against the protected SET. A push is GATED iff its destination is a protected
# branch: (1) the refspec explicitly names one (literal match, preceded by space/ / + :, ended at a token
# boundary — catches "origin master", "origin/master", "+master", "HEAD:master", "-u origin master",
# "origin<TAB>master"), which takes PRECEDENCE; else (2) it is a bare push and the CURRENT branch is itself
# protected. An explicit push of a NON-protected branch while checked out on a protected branch is
# conservatively gated via the CUR fallback — the safe over-gate direction (a backup push is best done
# from the branch itself, or via an escape hatch). Branch names are ERE-escaped so metachars match literally.
CUR=$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")   # v0.5.15: anchored to the pushed repo
TARGET=""; _cur_protected=""
while IFS= read -r B; do
  [ -n "$B" ] || continue
  [ "$CUR" = "$B" ] && _cur_protected="$B"
  esc=$(_ere_escape "$B")
  if printf '%s' "$CMD" | grep -qE "[[:space:]/+:]${esc}([[:space:]]|$)"; then TARGET="$B"; fi
done <<EOF
$(_resolve_protected)
EOF
[ -n "$TARGET" ] || TARGET="$_cur_protected"   # explicit refspec destination wins; else bare-push from a protected CUR
[ -n "$TARGET" ] || exit 0                      # not pushing a protected branch => allow (backup)
MAIN="$TARGET"

# Compound-command footgun (actionable error): a SINGLE command that both writes the pass marker AND pushes
# can NEVER pass on its OWN authority — this is a PreToolUse hook, so it reads the marker BEFORE the command
# runs; a same-command `write-marker` has not executed yet, leaving the marker as whatever a PRIOR /shipgate left
# (missing, or for a different commit) => one of the generic, baffling marker-validation denies below. We
# DETECT this shape here (an already-confirmed protected-branch push whose text also carries both the
# `write-marker` and `ship-gate` tokens) but only set a FLAG — the specific message is emitted by _gate_fail()
# ONLY on a marker-validation FAILURE. So a command that already holds a VALID pass is allowed (exit 0)
# regardless of these tokens (no false-deny), and a real lone `git push` never sets the flag.
COMPOUND=0
if printf '%s' "$CMD" | grep -q 'write-marker' && printf '%s' "$CMD" | grep -q 'ship-gate'; then COMPOUND=1; fi

# _gate_fail MSG: deny on a marker-validation failure. When the command is the compound write-marker+push
# shape, the ROOT CAUSE of the failure is that same-command stale marker, so surface the specific, actionable
# fix (run them as two separate commands — which /shipgate already does) instead of the generic reason.
_gate_fail() {
  if [ "$COMPOUND" = "1" ]; then
    deny "ship-gate: run 'write-marker' and 'git push' as SEPARATE Bash commands — do NOT combine them in one (e.g. NOT '… ship-gate.sh write-marker … && git push …'). This push-block hook checks the pass marker BEFORE your command runs, so a marker written in the SAME command has not taken effect yet, and the push is rejected. /shipgate already runs them as two separate steps. Next step: run /shipgate. It runs the gates, writes the marker and pushes, each as its own step."
  fi
  deny "$1"
}

# Resolve the marker via the COMMON git-dir (shared across all linked worktrees of the repo), anchored to
# $REPO_ROOT — the SAME path the disable sentinel uses (_GCDIR above) and the runner writes (lib/marker.sh
# sg_marker_path). This makes a marker written from the primary checkout, or from a worktree on a feature
# branch that integrated into the protected branch, visible to a hook firing from any worktree of the repo
# (worktree marker branch-mismatch fix). NOT --git-dir (per-worktree => invisible across worktrees) and NOT
# $REPO_ROOT/.git (a FILE in a linked worktree).
_MDIR=$(git -C "$REPO_ROOT" rev-parse --git-common-dir 2>/dev/null || echo "$REPO_ROOT/.git")
case "$_MDIR" in /*) : ;; *) _MDIR="$REPO_ROOT/$_MDIR" ;; esac
MARKER="$_MDIR/shipgate/last-pass.json"
[ -f "$MARKER" ] || _gate_fail "No ship-gate pass. Nothing has checked what this push would send to ${MAIN}. Next step: run /shipgate. It runs the checks and pushes when they pass."

# A marker jq cannot read (bad JSON, not an object, unreadable) must DENY. Under set -e a bare M_HEAD=$(jq …)
# exits with jq's own code (5 on a parse error), and only exit 2 or a deny document blocks the push: fail-open.
M_HEAD=$(jq -r '.head // empty' "$MARKER" 2>/dev/null) || M_HEAD=""
M_TS=$(jq -r '.ts // empty' "$MARKER" 2>/dev/null) || M_TS=""

# Guard: empty HEAD in marker is corrupt
[ -n "$M_HEAD" ] || _gate_fail "ship-gate marker is corrupt: the pass names no commit, so this push cannot be matched to a check. Next step: run /shipgate. It writes a fresh pass."

# Commit-identity check: the marker records the SHA of the protected branch that /shipgate verified. Compare it
# to the commit THIS push will actually LAND on the protected branch — NOT the session's checked-out HEAD
# (from a linked worktree on a feature branch the session HEAD is the feature tip, not the protected commit
# being pushed). All refs are resolved anchored to $REPO_ROOT so they are correct from a subdir / worktree.
#
# The landing commit depends on the refspec form:
#   * bare (`git push origin main`, `-u origin main`, `--all`): the local tip of $TARGET is what git sends.
#   * explicit `src:dst` (`feature:main`, `HEAD:main`, `+feature:main`): the SOURCE is what lands — $TARGET's
#     own ref is NOT sent and is irrelevant.
#
# F-SG-2026-07-01 — this used to resolve $TARGET unconditionally, which FAIL-OPENED on the explicit form:
# `git push origin feature:main` leaves local `main` untouched, so a valid marker for `main` still matched
# while UNGATED feature commits landed on the protected branch. (The old comment here claimed such a push
# "can never fail OPEN" — that only ever held for the mismatch direction.) So: when the command carries an
# explicit refspec aimed at $TARGET, resolve the SOURCE and compare THAT to the marker.
_ESC_T=$(_ere_escape "$TARGET")
# Split the command into whitespace-separated tokens (one per line) and keep those of the form
# [+]<src>:<dst> whose dst names $TARGET. git DWIM-resolves a push destination through exactly three
# branch spellings — bare `main`, `heads/main`, and fully-qualified `refs/heads/main` — so the dst
# alternation covers all three (NOT a leaky whitelist: these are the only prefixes git accepts for a
# branch ref; verified against a real bare remote). Token-anchored (^…$) so a dst that merely CONTAINS
# the branch name cannot match. Scans the RAW command ($CMD): a QUOTED refspec (`"feature:main"`) is a
# DOCUMENTED boundary (see the README scope paragraph + F-SG-2026-07-03) — the earlier quote-strip
# attempt was reverted because `${CMD//"/}` is super-quadratic in bash 3.2 (the platform floor) and
# reintroduced the very timeout fail-open the awk parser closed. TARGET detection above already scans
# $CMD the same way, so a refspec it flagged is visible here too.
_SRC_TOKENS=$(printf '%s' "$CMD" | tr ' \t\n' '\n\n\n' | grep -E "^\+?[^:]*:(refs/heads/|heads/)?${_ESC_T}$" || true)
if [ -n "$_SRC_TOKENS" ]; then
  # BOUND THE WORK BEFORE THE LOOP (fail-closed). The loop below spawns one `git rev-parse` per matched
  # token. A command padded with many refspec-looking tokens — even ones bash never sends to git (e.g.
  # hidden after a `#` comment) — would otherwise fan out into thousands of subprocesses and push the hook
  # past its 15s timeout, which Claude treats as NON-BLOCKING (= fail-open). That is the exact timeout
  # class the awk parser exists to close; the loop must not reopen it. A legitimate push names at most a
  # couple of refspecs to the protected branch, so any command with more than a small cap is rejected here
  # WITHOUT resolving a single ref. Counting is one O(n) grep pass (C), no per-token fork.
  # Two independent bounds, both fail-closed, both O(1)/O(n)-cheap — together they cap the loop's total work
  # so NO attacker-controlled command length can push the hook past its 15s timeout:
  #   (1) COUNT — one huge command can match thousands of short `…:main` tokens; each would cost a
  #       `git rev-parse`. >8 refspecs to the protected branch is never a real push, so reject before the loop.
  #   (2) SIZE — a SINGLE oversized token (e.g. `<1MB of a>:main`, count=1, so the count cap passes) would
  #       hit bash 3.2's O(n^2) `${_tok%%:*}` / `${_src#+}` pattern-strips below (~7.5s each at 1MB). A real
  #       refspec source is a ref name or a 40-char SHA; 4096 bytes is vast headroom. `${#var}` is not O(n^2).
  # This is the third guard against the SAME class in this file (after the reverted quote-strip and the
  # count cap): any work over the command text must be O(n) with no per-token subprocess, or fail-closed
  # bounded. A too-long refspec source cannot resolve anyway (git rejects it), so failing closed loses nothing.
  _NTOK=$(printf '%s\n' "$_SRC_TOKENS" | grep -c . 2>/dev/null || echo 0)
  [ "$_NTOK" -le 8 ] || _gate_fail "ship-gate: this push names too many refspecs to '${TARGET}' (${_NTOK}), so the gate cannot tell which commit would land. Next step: push with: git push origin ${TARGET}"
  [ "${#_SRC_TOKENS}" -le 4096 ] || _gate_fail "ship-gate: refspec to '${TARGET}' is unreasonably long, so the gate cannot tell which commit would land. Next step: push with: git push origin ${TARGET}"
  # Every matched refspec must resolve, and to the SAME commit — an exotic multi-refspec push landing two
  # different commits on one branch cannot be covered by a single-SHA marker, so it fails closed.
  _LANDING=""
  while IFS= read -r _tok; do
    [ -n "$_tok" ] || continue
    _src="${_tok%%:*}"                     # everything before the first colon is the source
    _src="${_src#+}"                       # drop a leading force marker (+feature:main)
    # An EMPTY source is `git push origin :main` — a DELETION of the protected branch. A pass marker
    # attests to a verified COMMIT; it can never authorize deleting the branch. Always fail closed.
    [ -n "$_src" ] || _gate_fail "ship-gate: refusing to delete the protected branch '${TARGET}' (empty refspec source). A ship-gate pass cannot authorize a branch deletion. Next step: none automatic. Deleting ${TARGET} is the owner's call: stop and ask the user."
    _sha=$(git -C "$REPO_ROOT" rev-parse --verify --quiet "${_src}^{commit}" 2>/dev/null || echo "")
    [ -n "$_sha" ] || _gate_fail "ship-gate: unable to resolve '${_src}', the source of the push to ${TARGET}. Git cannot find that name, so the gate cannot tell which commit would land. Next step: check the name, or push with: git push origin ${TARGET}"
    if [ -z "$_LANDING" ]; then _LANDING="$_sha"
    elif [ "$_LANDING" != "$_sha" ]; then
      _gate_fail "ship-gate: this push sends more than one commit to '${TARGET}', and a pass covers one. Next step: push with: git push origin ${TARGET}"
    fi
  done <<EOF
$_SRC_TOKENS
EOF
  PUSHED_SHA="$_LANDING"
else
  PUSHED_SHA=$(git -C "$REPO_ROOT" rev-parse "$TARGET" 2>/dev/null || echo "")
fi
[ -n "$PUSHED_SHA" ] || _gate_fail "ship-gate: unable to resolve the commit being pushed to ${TARGET}. Next step: check that ${TARGET} exists in this repo (git branch --list ${TARGET}), then run /shipgate."

# v0.5.10: say WHY the commits differ, so the next step is obvious. Every git call here is guarded and the result is
# only text in the deny message: nothing below can turn a deny into an allow (a non-zero exit from this hook allows, #68).
# BOUNDED on purpose: each walk reads at most 1000 commits, so a huge history cannot push the hook past its 15 s
# timeout (a timeout ALLOWS the push). No merge-base: its walk has no limit (Codex + security review, 2026-12-04).
_explain_moved(){
  case "$M_HEAD" in *[!0-9a-f]*) return 0 ;; esac   # only a commit id reaches git: never an option or a range
  # No grep -q, head or -m: an early close would SIGPIPE the walk and, under pipefail, drop the answer (agy round 2).
  # No count: a position in the walk is not the number of new commits once merges are involved (Codex round 2).
  if git -C "$REPO_ROOT" rev-list --max-count=1000 "$PUSHED_SHA" -- 2>/dev/null | grep -x -F "$M_HEAD" >/dev/null; then
    printf '%s' "New commits were added after the pass and were never checked."; return 0
  fi
  if git -C "$REPO_ROOT" rev-list --max-count=1000 "$M_HEAD" -- 2>/dev/null | grep -x -F "$PUSHED_SHA" >/dev/null; then
    printf '%s' "This push sends an older commit than the one checked."; return 0
  fi
  printf '%s' "The pushed commit does not build on the checked one: the branch was rewritten after the pass (a rebase, reset or amend), a different branch is being pushed, or more than 1000 commits were added."
}
if [ "$M_HEAD" != "$PUSHED_SHA" ]; then
  _why=$(_explain_moved 2>/dev/null) || _why=""
  _gate_fail "ship-gate pass is for a different commit. The pass checked ${M_HEAD:0:12}; this push sends ${PUSHED_SHA:0:12}. ${_why} Next step: run /shipgate. It checks what changed and pushes it all in one go."
fi

# Guard: M_TS must be a non-empty non-negative integer to avoid arithmetic crash
# The whole value must be digits (a case pattern, not grep: grep accepts a value if ANY line is digits), at most
# 12 of them (bash arithmetic wraps silently on huge values), read as base 10 (10#: "08" is invalid octal), and not
# in the future. Each of those used to make the age test error out or go negative, and the hook allowed the push.
case "$M_TS" in ''|*[!0-9]*) _gate_fail "ship-gate marker is corrupt: its time is not a number. Next step: run /shipgate. It writes a fresh pass." ;; esac
[ "${#M_TS}" -le 12 ] || _gate_fail "ship-gate marker is corrupt: its time is too long to be real. Next step: run /shipgate. It writes a fresh pass."

NOW=$(date +%s)
M_AGE=$((NOW - 10#$M_TS))
[ "$M_AGE" -ge -60 ] || _gate_fail "ship-gate marker is corrupt (its time is in the future). Next step: run /shipgate. It writes a fresh pass."
[ "$M_AGE" -le "$TTL" ] || _gate_fail "ship-gate pass expired (>${TTL}s). The pass is ${M_AGE}s old. A pass lasts ${TTL}s so a push never rides on an old check. Next step: run /shipgate again."

# --- Validate marker.branch matches push target ---
# Guarded like .head/.ts. Reachable only if the marker changes between reads (a concurrent write-marker truncates it).
M_BRANCH=$(jq -r '.branch // empty' "$MARKER" 2>/dev/null) || M_BRANCH=""
[ "$M_BRANCH" = "$TARGET" ] || _gate_fail "ship-gate pass is for branch '${M_BRANCH}', not '${TARGET}'. Next step: run /shipgate. It checks ${TARGET} and writes a pass for it."

# --- v0.5.9 (Hole A): the push must go to ORIGIN ---
# write-marker re-runs the secret scan on what ORIGIN does not have yet (secret-scan.sh: R=origin). A valid marker
# therefore says nothing about a push to another remote, a URL or a path: that push could send commits nobody
# scanned. So every push in this command must name origin, or (bare push) resolve to origin the way git does.
# No origin but other remotes: the scan excluded nothing and read every commit reachable from the branch, so any
# remote is covered. No remotes at all: the scan read no commits, so no destination is covered.
# Every read below falls back to a DENY (#68): a non-2 exit from this hook would ALLOW the push.
_default_push_remote(){ local r=""
  r=$(git -C "$REPO_ROOT" config --get "branch.$CUR.pushRemote" 2>/dev/null) || r=""
  [ -n "$r" ] || { r=$(git -C "$REPO_ROOT" config --get remote.pushDefault 2>/dev/null) || r=""; }
  [ -n "$r" ] || { r=$(git -C "$REPO_ROOT" config --get "branch.$CUR.remote" 2>/dev/null) || r=""; }
  [ -n "$r" ] || r=origin
  printf '%s\n' "$r"; }
# _DEST_AWK: print the destination of every `git ... push` in the command, one per line; "@DEFAULT@" for a push
# that names none (git then picks pushRemote / pushDefault / the branch remote / origin). One O(n) awk pass, like
# _AWK_PROG: bash ${s//x/y} is quadratic, took 23 s on an 8 KB command, and a hook that times out ALLOWS the push.
# Output lines are "N" or "D:<word>", so no word in the command can pose as "no destination named".
# A crude reader on purpose: the awk parser above already decided this IS a push; this only reads where it goes.
# When unsure it prints a word that is not "origin", which denies (the safe direction):
#   (git -c)  a push whose git carries -c / --config-env, which can repoint origin for this one command;
#   (--repo)  a push that names its repository with --repo, whose precedence rules are easy to misread.
_DEST_AWK='
{ buf = buf (NR > 1 ? "\n" : "") $0 }
function emit_tok() { if (started) { n++; tok[n] = cur; sep[n] = 0 }; cur = ""; clen = 0; started = 0 }
# A word stops growing at 1024 characters: no git word, option or remote name is that long, and appending to a
# huge word one character at a time is quadratic (30 s for a 1 MB quoted message without this cap).
function add(x) { if (clen < 1024) { cur = cur x; clen++ }; started = 1 }
END {
  # Tokenize ONCE, honoring quotes the way the shell does, in one pass (measured: a 200 KB command, or a 200 KB
  # quoted message, is checked in under 5 s; the hook times out at 15 s). Quote characters are removed; an unquoted
  # separator (; & | ( ) newline backtick) becomes a separator token, so "git push" inside a quoted commit
  # message, or a quoted -C path with spaces or parentheses, stays one ordinary word.
  # Characters come from split(), not substr(): in BWK awk (macOS) substr re-walks the string on every call,
  # which made this reader quadratic (16 s at 1 MB). Same technique as _AWK_PROG.
  # A backslash-newline is removed where the shell removes it (unquoted, or inside double quotes), and NOT inside
  # a comment, which always ends at the newline.
  Q = "\047"; L = split(buf, ch, ""); n = 0; cur = ""; clen = 0; started = 0; qs = ""; bareop = 0
  for (i = 1; i <= L; i++) {
    c = ch[i]; pb = bareop; bareop = 0       # pb: the previous character was a bare (unquoted, unescaped) < or >
    if (qs == Q) { if (c == Q) qs = ""; else add(c); continue }
    if (qs == "A") {                       # ANSI-C quoting (dollar-quote): a backslash escapes the next character
      if (c == "\\" && i < L) { add(ch[i + 1]); i++; continue }
      if (c == Q) qs = ""; else add(c)
      continue
    }
    if (qs == "\"") {
      if (c == "\\" && i < L) {
        d = ch[i + 1]
        if (d == "\n") { i++; continue }
        if (d == "\"" || d == "\\" || d == "$" || d == "`") { add(d); i++; continue }
      }
      if (c == "\"") qs = ""; else add(c)
      continue
    }
    if (c == "\\" && i < L) { if (ch[i + 1] != "\n") add(ch[i + 1]); i++; continue }
    if (c == "$" && i < L && ch[i + 1] == Q) { qs = "A"; started = 1; i++; continue }
    if (c == Q || c == "\"") { qs = c; started = 1; continue }
    if (c == "#" && !started) { while (i < L && ch[i + 1] != "\n") i++; continue }   # a comment, up to the newline
    # & next to < or > is part of a redirection (>&2, 2>&1, &>file), not a command separator.
    if (c == "&" && (pb || (i < L && ch[i + 1] == ">"))) { add(c); continue }
    if (c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "\n" || c == "`") { emit_tok(); n++; tok[n] = ""; sep[n] = 1; continue }
    if (c == " " || c == "\t") { emit_tok(); continue }
    add(c); if (c == ">" || c == "<") bareop = 1
  }
  emit_tok(); n++; tok[n] = ""; sep[n] = 1
  st = 0; skip = 0; have = 0; cfg = 0; envc = 0; pending = ""; bro = 1
  # st: 0 = at command position, 1 = after git (global options), 2 = after push, 3 = some other command,
  # 4 = after "git branch"
  # v0.5.10: the hook reads the branch tip BEFORE the command runs, so any other git command in the same command could
  # add or move commits the pass never covered. pending holds the first such command; END prints "M:<command>". Only a
  # short list of subcommands that cannot move a ref is let through. Everything else counts, including aliases and
  # unknown subcommands: a false block costs one extra step (run it alone, then the same push alone).
  for (i = 1; i <= n; i++) {
    t = tok[i]
    if (sep[i]) { if (st == 2 && !have) print "N"; if (st == 4 && !bro && pending == "") pending = "branch"; st = 0; skip = 0; have = 0; cfg = 0; envc = 0; continue }
    # skip counts words still owed to an option value or a redirection target. A redirection met while an option
    # value is owed is not that value (--push-option 2>&1 ci.skip: ci.skip is the value).
    if (skip > 0 && t !~ /[<>]/) { skip--; continue }
    if (t ~ /[<>]/ && st != 2 && st != 3) {   # a redirection before or around the command word: not a word
      pre = t; sub(/[<>].*$/, "", pre)
      if (pre ~ /^[0-9]*&?$/) { if (t ~ /^[0-9]*&?[<>]+&?$/) skip++; continue }
    }
    if (st == 0) {
      # Only the command word counts, like _AWK_PROG: "echo run git push to deploy" is not a push.
      if (t ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        # An assignment before the command. Only the ones that can repoint origin for this command count.
        if (t ~ /^(GIT_CONFIG[A-Z0-9_]*|GIT_DIR|GIT_WORK_TREE|GIT_COMMON_DIR|GIT_NAMESPACE|HOME|XDG_CONFIG_HOME)=/) envc = 1
      }
      else if (t == "git" || t ~ /\/git$/) { st = 1; cfg = envc }
      # Shell keywords and simple wrappers leave the next word in command position: if git push ...; then ...
      else if (t == "if" || t == "then" || t == "else" || t == "elif" || t == "do" || t == "while" || t == "until" || t == "!" || t == "{") { }
      else if (t == "sudo" || t == "command" || t == "env" || t == "exec" || t == "time" || t == "nohup" || t ~ /^-/) { }
      else st = 3
    } else if (st == 1) {
      if (t == "-c" || t == "--config-env") { cfg = 1; skip++ }
      else if (t ~ /^-c./ || t ~ /^--config-env=/) cfg = 1
      else if (t == "-C" || t == "--git-dir" || t == "--work-tree" || t == "--namespace" || t == "--super-prefix") skip++
      else if (t ~ /^-/) { }
      else if (t == "push") { st = 2; have = 0; if (cfg) { print "D:(git -c or GIT_ env)"; have = 1 } }
      else if (t == "branch") { st = 4; bro = 1 }
      else if (t ~ /^(status|log|diff|show|add|rev-parse|ls-files|ls-remote|describe|blame|grep|shortlog|show-ref|for-each-ref|cat-file|rev-list|merge-base|count-objects|help|version|reflog|diff-tree|name-rev|check-ignore|rm|mv|restore|notes)$/) st = 3
      else { if (pending == "") pending = t; st = 3 }
    } else if (st == 4) {
      # git branch moves nothing when it only lists or shows. Any other argument (-f, -m, -C, --forc, a new name, ...)
      # counts as a possible move; the separator above records it.
      if (t !~ /^(--show-current|--list|-l|-a|-r|-v|-vv|--all|--remotes|--verbose)$/) bro = 0
    } else if (st == 2) {
      if (have) continue
      if (t ~ /[<>]/) {                    # a redirection is never the destination: 2>/dev/null, origin>/dev/null
        pre = t; sub(/[<>].*$/, "", pre)      # origin2>x is the word origin2, but 2>x and &>x are only redirections
        if (pre ~ /^[0-9]*&?$/) { if (t ~ /^[0-9]*&?[<>]+&?$/) skip++; continue }
        t = pre
      }
      if (t == "--repo" || t ~ /^--repo=/) { print "D:(--repo)"; have = 1 }
      else if (t == "-o" || t == "--push-option" || t == "--receive-pack" || t == "--exec" || t == "--recurse-submodules") skip++
      else if (t ~ /^-[^-]/ && index(substr(t, 2), "o") == length(t) - 1) skip++   # -uo X: o is last, X is its value; -ohello carries its own
      else if (t ~ /^-/) { }
      else { print "D:" t; have = 1 }
    }
  }
  # ANYWHERE in the command, not only before a push: a loop, a $(...) or a later push can run it first (security review,
  # 2026-12-04). fetch (a configured refspec can move main), tag (a pushed tag is a refspec source) and stash (stash
  # branch moves HEAD) are deliberately NOT on the read-only list (Codex, agy, round 2).
  if (pending != "") print "M:" pending
}'
_REMS=$(git -C "$REPO_ROOT" remote 2>/dev/null) || _gate_fail "ship-gate: could not read this repo's remotes, so where this push goes is unknown. Next step: check that this folder is a working git repo (git remote -v), then run /shipgate."
_HAS_ORIGIN=0; case $'\n'"$_REMS"$'\n' in *$'\n'origin$'\n'*) _HAS_ORIGIN=1 ;; esac
# Over 200 KB the one-pass reader slows down (measured 1 s at 250 KB, 16 s at 1 MB; the hook times out at 15 s,
# and a timed-out hook ALLOWS the push). A real push command is short, so a huge one is denied outright.
# v0.5.10: the reader now runs for EVERY repo, because the branch-move check below applies to every repo.
# Count BYTES, not characters: in a UTF-8 locale ${#CMD} counts characters, and 200,000 of them can be 800 KB (Codex, 2026-12-04).
# A local LC_ALL=C makes bash count bytes, with no extra process that could stall (Codex round 2).
_byte_len(){ local LC_ALL=C; printf '%s' "${#CMD}"; }
_CMD_BYTES=$(_byte_len 2>/dev/null) || _CMD_BYTES=""
case "$_CMD_BYTES" in ''|*[!0-9]*) _CMD_BYTES=999999999 ;; esac
[ "$_CMD_BYTES" -le 200000 ] || _gate_fail "ship-gate: this command is too long to check where the push goes. Next step: run the push as its own short command. If it was meant for origin, that is: git push origin ${TARGET}"
_DESTS=$(printf '%s' "$CMD" | awk "$_DEST_AWK" 2>/dev/null) || _DESTS=""
[ -n "$_DESTS" ] || _gate_fail "ship-gate: could not tell where this push goes. Next step: if this push was meant for origin, push with: git push origin ${TARGET}. Otherwise stop and ask the user."
# A for loop over the lines, not a here-document: a here-document needs a temp file, and where none can be
# written the loop would read nothing and fall through to exit 0 (Codex, 2026-12-04).
set -f; _OIFS=$IFS; IFS='
'
# v0.5.10 (Codex #2): a git command that moves a branch, run BEFORE the push in this same command. The pass matched
# the tip as it is NOW, before the command runs; the commit, merge or pull would then add commits nobody checked.
for _d in $_DESTS; do
  case "$_d" in
    M:*) _mv=${_d#M:}
         _gate_fail "ship-gate: this command runs 'git ${_mv}' in the same command as a push to ${TARGET}. The gate checks ${TARGET} before the command runs (the pass covers commit ${M_HEAD:0:12}), so it cannot see what 'git ${_mv}' changes. Next step: run the 'git ${_mv}' part on its own, then run the same push on its own, unchanged. If nothing new was committed, the push goes through on the current pass. If new commits were added, the push is blocked again and the next step is /shipgate, which checks them and pushes everything together." ;;
  esac
done
if [ "$_HAS_ORIGIN" = 1 ] || [ -z "$_REMS" ]; then
  for _d in $_DESTS; do
    [ -n "$_d" ] || continue
    # Every line is "N" (no destination named) or "D:<word>"; a word in the command can never look like "N".
    case "$_d" in N) _d=$(_default_push_remote) ;; D:*) _d=${_d#D:} ;; *) _d="(unreadable)" ;; esac
    if [ "$_d" = origin ]; then
      [ "$_HAS_ORIGIN" = 1 ] && continue
      # No remotes at all: git refuses "origin" unless it resolves as a path or through a url.*.insteadOf rewrite.
      if [ ! -e "$REPO_ROOT/origin" ] && [ ! -e "$_PUSHDIR/origin" ] \
         && ! git -C "$REPO_ROOT" config --get-regexp '^url\..*\.(push)?insteadof$' 2>/dev/null | grep -qE '[[:space:]]origin$'; then
        continue
      fi
    fi
    if [ "$_HAS_ORIGIN" = 1 ]; then
      _gate_fail "ship-gate: this push goes to '${_d}', not origin. The secret scan behind this pass only checked what origin does not have yet, so it cannot cover another destination. Next step: if this push was meant for origin, push with: git push origin ${TARGET}. Pushing ${TARGET} anywhere else is the user's call: stop and ask."
    fi
    _gate_fail "ship-gate: this repo has no remotes, so the secret scan read no commits and a push to '${_d}' would send commits nobody scanned. Next step: add the remote as origin (git remote add origin <url>), then run /shipgate."
  done
fi
IFS=$_OIFS; set +f

exit 0
