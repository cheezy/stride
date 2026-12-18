#!/usr/bin/env bash
# test-continuous-skip.sh — tests for stride-skip-list.sh (and its twin).
#
# Each case runs the helper in a fresh temp project and asserts its stdout,
# its exit code and what it left in .stride/.session-skip. The whole suite
# runs against stride-skip-list.sh, then again against stride-skip-list.ps1
# when pwsh is on PATH, so the twin is held to the same contract. The clock
# is fixed with STRIDE_SKIP_NOW wherever a case depends on it.
#
# Run: bash hooks/test-continuous-skip.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKIP_SH="$SCRIPT_DIR/stride-skip-list.sh"
SKIP_PS1="$SCRIPT_DIR/stride-skip-list.ps1"
CONT_DOC="$SCRIPT_DIR/../skills/stride-workflow/optional-continuous-mode.md"

if [ ! -x "$SKIP_SH" ]; then
  echo "FATAL: $SKIP_SH is not executable" >&2
  exit 1
fi

# Hermetic: nothing inherited may steer the script under test.
unset CLAUDE_SESSION_ID CLAUDE_PROJECT_DIR STRIDE_SKIP_NOW

PASS=0
FAIL=0
RED=$(printf '\033[31m')
GREEN=$(printf '\033[32m')
RESET=$(printf '\033[0m')

pass() { echo "${GREEN}PASS${RESET} $1"; PASS=$((PASS+1)); }
fail() { echo "${RED}FAIL${RESET} $1"; FAIL=$((FAIL+1)); }

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    pass "$label ($actual)"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_true() {
  local label="$1"; shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-continuous-skip.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

USAGE='usage: stride-skip-list.sh add <IDENTIFIER> <reason> [+seconds|epoch] | list | exclude | clear'
NOW=1800000000
TAB=$(printf '\t')

new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  SKIPF="$PROJ/.stride/.session-skip"
}

# run_skip <session-id|-> <args...> — runs the implementation under test with
# the clock at $NOW (or $T_NOW); sets OUT and RC.
run_skip() {
  local sid="$1"; shift
  local envs=(CLAUDE_PROJECT_DIR="$PROJ" STRIDE_SKIP_NOW="${T_NOW:-$NOW}")
  [ "$sid" = "-" ] || envs+=(CLAUDE_SESSION_ID="$sid")
  if [ "$IMPL" = ps1 ]; then
    OUT=$(env "${envs[@]}" pwsh -NoProfile -File "$SKIP_PS1" "$@" 2>/dev/null)
  else
    OUT=$(env "${envs[@]}" bash "$SKIP_SH" "$@" 2>/dev/null)
  fi
  RC=$?
}

# line <sid> <ID> <reason> <recheck> <added> — one hand-written entry.
line() { printf '%s\t%s\t%s\t%s\t%s\n' "$@" >> "$SKIPF"; }

run_suite() {
  local tag="$IMPL"

  # --- "add records identifier, reason and recheck time" -------------------
  new_project
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add records identifier, reason and recheck time: stdout" "added" "$OUT"
  assert_eq "[$tag] add: exit" 0 "$RC"
  assert_eq "[$tag] add: one five-field line" "sess-A${TAB}W21${TAB}failed${TAB}0${TAB}$NOW" "$(cat "$SKIPF")"
  assert_eq "[$tag] add: list shows it" "W21 failed 0" "$(run_skip sess-A list; printf '%s' "$OUT")"
  run_skip sess-A add W22 hook_blocked +600
  assert_eq "[$tag] add: +600 is stored as now+600" "W22 hook_blocked $((NOW + 600))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add W23 waiting_external
  assert_eq "[$tag] add: waiting_external defaults to +3600" "W23 waiting_external $((NOW + 3600))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add W24 claim_blocked
  assert_eq "[$tag] add: claim_blocked defaults to +900" "W24 claim_blocked $((NOW + 900))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  run_skip sess-A add w25 review_blocked "$((NOW + 100))"
  assert_eq "[$tag] add: lower case is stored upper case, an absolute epoch kept" "W25 review_blocked $((NOW + 100))" "$(run_skip sess-A list; printf '%s' "$OUT" | tail -n 1)"
  if [ "$IMPL" = sh ]; then
    assert_eq "[$tag] add: the file is private" "600" "$(stat -f '%Lp' "$SKIPF" 2>/dev/null || stat -c '%a' "$SKIPF")"
  fi
  local before bad
  before=$(cat "$SKIPF")
  for bad in "W2;rm" "W1&x=1" "W1,W2" "W" "123" "W12345678901" "ABCDEFGHIJK1" "W 1" ""; do
    run_skip sess-A add "$bad" failed
    assert_eq "[$tag] add refuses identifier <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  for bad in "pwned" "FAILED" ""; do
    run_skip sess-A add W30 "$bad"
    assert_eq "[$tag] add refuses reason <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  for bad in "+0" "+abc" "+86401" "-5" "$((NOW - 1))" "$NOW" "$((NOW + 86401))" "soon"; do
    run_skip sess-A add W30 failed "$bad"
    assert_eq "[$tag] add refuses recheck <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  run_skip sess-A add W30
  assert_eq "[$tag] add refuses too few arguments" "$USAGE|2" "$OUT|$RC"
  run_skip sess-A add W30 failed +5 extra
  assert_eq "[$tag] add refuses too many arguments" "$USAGE|2" "$OUT|$RC"
  for bad in "" "bogus" "list x" "exclude x" "clear x"; do
    # shellcheck disable=SC2086
    run_skip sess-A $bad
    assert_eq "[$tag] bad arguments <$bad>" "$USAGE|2" "$OUT|$RC"
  done
  assert_eq "[$tag] refused calls leave the file unchanged" "$before" "$(cat "$SKIPF")"

  # --- without CLAUDE_PROJECT_DIR the helper finds the root by .stride.md ----
  new_project
  : > "$PROJ/.stride.md"
  mkdir -p "$PROJ/nested/deeper"
  if [ "$IMPL" = ps1 ]; then
    (cd "$PROJ/nested/deeper" && env CLAUDE_SESSION_ID=sess-A STRIDE_SKIP_NOW="$NOW" pwsh -NoProfile -File "$SKIP_PS1" add W21 failed >/dev/null 2>&1)
  else
    (cd "$PROJ/nested/deeper" && env CLAUDE_SESSION_ID=sess-A STRIDE_SKIP_NOW="$NOW" bash "$SKIP_SH" add W21 failed >/dev/null 2>&1)
  fi
  assert_eq "[$tag] from a nested directory the entry lands at the .stride.md root" "W21" "$(cut -f2 "$SKIPF" 2>/dev/null)"
  assert_true "[$tag] from a nested directory no second skip file is written" test ! -e "$PROJ/nested/deeper/.stride"

  # --- bash: a symlinked working directory still finds the .stride.md root ---
  if [ "$IMPL" = sh ]; then
    new_project
    : > "$PROJ/.stride.md"
    mkdir -p "$PROJ/nested"
    ln -s "$PROJ/nested" "$TMP_ROOT/link.$$"
    (cd "$TMP_ROOT/link.$$" && env CLAUDE_SESSION_ID=sess-A STRIDE_SKIP_NOW="$NOW" bash "$SKIP_SH" add W41 failed >/dev/null 2>&1)
    assert_eq "[$tag] from a symlinked directory the entry lands at the root" "W41" "$(cut -f2 "$SKIPF" 2>/dev/null)"
    rm -f "$TMP_ROOT/link.$$"
  fi

  # --- a zero-padded test clock is decimal, never octal ---------------------
  new_project
  if [ "$IMPL" = ps1 ]; then
    (cd "$PROJ" && env CLAUDE_PROJECT_DIR="$PROJ" CLAUDE_SESSION_ID=sess-A STRIDE_SKIP_NOW=01000000000 pwsh -NoProfile -File "$SKIP_PS1" add W31 claim_blocked >/dev/null 2>&1)
  else
    (cd "$PROJ" && env CLAUDE_PROJECT_DIR="$PROJ" CLAUDE_SESSION_ID=sess-A STRIDE_SKIP_NOW=01000000000 bash "$SKIP_SH" add W31 claim_blocked >/dev/null 2>&1)
  fi
  assert_eq "[$tag] a zero-padded clock gives a decimal recheck" "1000000900" "$(cut -f4 "$SKIPF" 2>/dev/null)"

  # --- a hand-edited lower-case line is listed in upper case ----------------
  new_project
  mkdir -p "$PROJ/.stride"
  printf 'sess-A\tw21\tfailed\t0\t%s\n' "$NOW" > "$SKIPF"
  run_skip sess-A exclude
  assert_eq "[$tag] exclude prints a lower-case entry in upper case" "W21" "$OUT"

  # --- add reports a failed write as "not added", never as an error ---------
  new_project
  : > "$PROJ/.stride"
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add cannot create .stride/: not added" "not added|0" "$OUT|$RC"
  assert_true "[$tag] add cannot create .stride/: nothing written" test -f "$PROJ/.stride"
  new_project
  mkdir -p "$SKIPF"
  run_skip sess-A add W21 failed
  assert_eq "[$tag] add cannot append to the skip file: not added" "not added|0" "$OUT|$RC"
  assert_true "[$tag] add cannot append: the path is left as it was" test -d "$SKIPF"

  # --- "an entry past its recheck time is dropped" -------------------------
  new_project
  mkdir -p "$PROJ/.stride"
  line sess-A W1 waiting_external $((NOW - 10)) $((NOW - 100))
  line sess-A W2 waiting_external "$NOW" $((NOW - 100))
  line sess-A W3 waiting_external $((NOW + 1)) $((NOW - 100))
  run_skip sess-A exclude
  assert_eq "[$tag] an entry past its recheck time is dropped (recheck == now counts as past)" "W3" "$OUT"
  T_NOW=$((NOW + 1)) run_skip sess-A exclude
  assert_eq "[$tag] the same entry is offered again once its time passes" "" "$OUT"
  assert_eq "[$tag] reads never rewrite the file" 3 "$(wc -l < "$SKIPF" | tr -d ' ')"

  # --- "a malformed line or a non-identifier is ignored" -------------------
  new_project
  mkdir -p "$PROJ/.stride"
  {
    printf 'sess-A\tW1\tfailed\t0\n'
    printf 'sess-A\tW2\tfailed\t0\t%s\textra\n' "$NOW"
    printf '\n'
    printf 'sess-A\tW\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\t123\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW12345678901\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tABCDEFGHIJK1\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW1;x\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW1&x=1\tfailed\t0\t%s\n' "$NOW"
    printf 'sess-A\tW3\tpwned\t0\t%s\n' "$NOW"
    printf 'sess-A\tW4\tfailed\tabc\t%s\n' "$NOW"
    printf 'sess-A\tW5\tfailed\t0\t\n'
    printf 'sess-A\tW6\tfailed\t1234567890123\t%s\n' "$NOW"
    printf 'garbage line with no tabs\n'
    printf 'sess-A\tW7\tfailed\t0\t%s\r\n' "$NOW"
    printf 'sess-A\tW8\tabandoned\t0\t%s' "$NOW"
  } > "$SKIPF"
  run_skip sess-A exclude
  assert_eq "[$tag] a malformed line or a non-identifier is ignored" "W7,W8" "$OUT"
  assert_eq "[$tag] malformed lines: exit" 0 "$RC"
  run_skip sess-A list
  assert_eq "[$tag] malformed lines: list shows only the valid entries" "W7 failed 0|W8 abandoned 0" "$(printf '%s' "$OUT" | tr '\n' '|')"

  # --- "a missing or empty skip file prints nothing" -----------------------
  new_project
  run_skip sess-A list
  assert_eq "[$tag] a missing or empty skip file prints nothing (list, no .stride/)" "|0" "$OUT|$RC"
  run_skip sess-A exclude
  assert_eq "[$tag] missing file: exclude prints nothing" "|0" "$OUT|$RC"
  run_skip sess-A clear
  assert_eq "[$tag] missing file: clear still prints cleared" "cleared|0" "$OUT|$RC"
  mkdir -p "$PROJ/.stride"; : > "$SKIPF"
  run_skip sess-A list
  assert_eq "[$tag] empty file: list prints nothing" "|0" "$OUT|$RC"
  run_skip sess-A exclude
  assert_eq "[$tag] empty file: exclude prints nothing" "|0" "$OUT|$RC"

  # --- "two adds at once keep both entries" --------------------------------
  new_project
  run_skip sess-A add W1 failed &
  run_skip sess-A add W2 failed &
  wait
  run_skip sess-A exclude
  assert_eq "[$tag] two adds at once keep both entries" "2" "$(printf '%s' "$OUT" | tr ',' '\n' | grep -c .)"
  if [ "$IMPL" = sh ]; then
    local i
    for i in $(seq 1 20); do run_skip sess-A add "C$i" failed & done
    wait
    assert_eq "[$tag] twenty adds at once keep twenty whole lines" 22 "$(grep -c "^sess-A${TAB}[A-Z]*[0-9]*${TAB}failed${TAB}0${TAB}[0-9]*\$" "$SKIPF")"
  fi

  # --- "a new session starts with an empty skip list" ----------------------
  new_project
  run_skip sess-A add W1 failed
  run_skip sess-B list
  assert_eq "[$tag] a new session starts with an empty skip list (another session)" "" "$OUT"
  run_skip - list
  assert_eq "[$tag] an unset session id does not read another session's entries" "" "$OUT"
  run_skip - add W2 failed
  run_skip - exclude
  assert_eq "[$tag] two unknown sessions match, which is why Step 0 clears" "W2" "$OUT"
  run_skip sess-A clear
  assert_eq "[$tag] clear: stdout" "cleared" "$OUT"
  assert_true "[$tag] clear removes the file" test ! -e "$SKIPF"
  run_skip sess-A list
  assert_eq "[$tag] after clear the same session's list is empty" "" "$OUT"
  assert_true "[$tag] Step 0 of continuous mode clears the skip list" \
    grep -q 'stride-skip-list.sh" clear' "$CONT_DOC"

  # --- "exclude prints a comma list of live entries" -----------------------
  new_project
  run_skip sess-A add W3 failed
  run_skip sess-A add W1 abandoned
  run_skip sess-A add W3 hook_blocked
  T_NOW=$((NOW - 100)) run_skip sess-A add W9 waiting_external +50
  run_skip sess-A exclude
  assert_eq "[$tag] exclude prints a comma list of live entries" "W1,W3" "$OUT"
  assert_true "[$tag] exclude: one line of identifiers and commas" \
    sh -c "printf '%s\n' '$OUT' | grep -qE '^[A-Z]{1,10}[0-9]{1,10}(,[A-Z]{1,10}[0-9]{1,10})*\$'"
  # --- a UTF-8 byte-order mark on the first line (W3324) --------------------
  # Windows PowerShell 5.1's Out-File writes one; both halves must read past it.
  new_project
  mkdir -p "$PROJ/.stride"
  printf '\xEF\xBB\xBF' > "$SKIPF"
  line sess-A W300 failed 0 "$NOW"
  line sess-A W301 failed 0 "$NOW"
  run_skip sess-A exclude
  assert_eq "[$tag] a byte-order mark on the first line is not part of the session id" "W300,W301" "$OUT"
  # An ignorable character in the session id or the reason is a different
  # value on both halves: PowerShell compares them ordinally, as bash does.
  new_project
  mkdir -p "$PROJ/.stride"
  line "sess-A$(printf '\xE2\x80\x8B')" W310 failed 0 "$NOW"
  line sess-A W311 "fai$(printf '\xC2\xAD')led" 0 "$NOW"
  line sess-A W312 failed 0 "$NOW"
  run_skip sess-A exclude
  assert_eq "[$tag] an ignorable character in the session id or reason is not a match" "W312" "$OUT"
  if [ "$IMPL" = sh ]; then
    new_project
    for i in $(seq 1 55); do run_skip sess-A add "K$i" failed; done
    run_skip sess-A exclude
    assert_eq "[$tag] exclude caps at the server's 50" 50 "$(printf '%s' "$OUT" | tr ',' '\n' | grep -c .)"
    assert_true "[$tag] the cap keeps the most recent entries" sh -c "printf '%s' '$OUT' | grep -q '^K6,K7,.*,K55\$'"
  fi
}

# --- the README and the mode docs name the same dispositions ---------------
README_DOC="$SCRIPT_DIR/../README.md"
DISP_DOC="$SCRIPT_DIR/../skills/stride-workflow/optional-dispatcher-mode.md"
readme_para=$(grep '^\*\*When a task cannot be finished\.\*\*' "$README_DOC")
cont_table=$(sed -n '/^#### A task the loop cannot finish/,/^### /p' "$CONT_DOC")
for d in failed review_blocked abandoned hook_blocked not_implementable; do
  assert_true "README names the skip disposition <$d>" sh -c 'printf "%s" "$1" | grep -q "\`$2\`"' _ "$readme_para" "$d"
  assert_true "optional-continuous-mode.md skips <$d> (its Reason column)" sh -c 'printf "%s" "$1" | grep -q "| \`$2\` | "' _ "$cont_table" "$d"
done
# not_implementable is a failure.kind, so it sits in the `failed` row.
for d in failed review_blocked abandoned hook_blocked; do
  assert_true "optional-dispatcher-mode.md skips <$d> in continuous mode" \
    sh -c 'grep "^| \`$1\`" "$2" | grep -q "In continuous mode"' _ "$d" "$DISP_DOC"
done
assert_true "optional-dispatcher-mode.md skips <not_implementable> in its failed row" \
  sh -c 'grep "^| \`failed\`" "$1" | grep -q "In continuous mode[^|]*not_implementable"' _ "$DISP_DOC"

IMPL=sh run_suite
if command -v pwsh >/dev/null 2>&1; then
  IMPL=ps1 run_suite
else
  echo "-- pwsh not on PATH: the PowerShell twin was not run"
fi

echo
echo "test-continuous-skip.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
