#!/usr/bin/env bash
# test-stride-stop-gate.sh — tests for terminal state 5 of stride-stop-gate
# (W3002): the stop is permitted while continuous mode is waiting for work;
# and (W3324) the unfollowed-completion branch defers to a running stride
# subagent, a task runner above all, and never names a skipped task claimable.
#
# The older stop-gate behaviour is covered by Groups 34 and 35 of
# test-stride-hook.sh (and 35 and 36 of test-stride-hook.ps1). This suite
# covers the waiting record, .stride/.continuous-waiting, and how it meets
# the session-scoped mode file and today's rules, and the W3324 behaviour on
# both halves: the running-subagent check and the session skip list.
#
# Every case runs against stride-stop-gate.sh, and — when pwsh is installed —
# against stride-stop-gate.ps1 as well, asserting the same verdict from both.
# Both halves talk to a local python3 HTTP stub on 127.0.0.1, so the
# "claimable task" and "claim still held" blocks are real blocks, not a
# network failure that happens to permit.
#
# Run: bash hooks/test-stride-stop-gate.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GATE_SH="$SCRIPT_DIR/stride-stop-gate.sh"
GATE_PS1="$SCRIPT_DIR/stride-stop-gate.ps1"

# Hermetic: nothing inherited may steer the gate under test.
unset CLAUDE_SESSION_ID CLAUDE_PROJECT_DIR STRIDE_ALLOW_STOP STRIDE_STOP_GATE_MAX_BLOCKS

for _need in jq python3; do
  command -v "$_need" > /dev/null 2>&1 || { echo "FATAL: $_need is required" >&2; exit 1; }
done

HAVE_PWSH=no
command -v pwsh > /dev/null 2>&1 && HAVE_PWSH=yes

PASS=0
FAIL=0
RED=$(printf '\033[31m')
GREEN=$(printf '\033[32m')
RESET=$(printf '\033[0m')

pass() { echo "${GREEN}PASS${RESET} $1"; PASS=$((PASS+1)); }
fail() { echo "${RED}FAIL${RESET} $1"; FAIL=$((FAIL+1)); }

assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1 (expected '$2', got '$3')"; fi
}

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-stride-stop-gate.XXXXXX")
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

# --- Local API stub ---
# /api/tasks/next answers with a claimable task (W9001), so a completion with
# no waiting permit BLOCKS. /api/tasks/W9000 answers with a live claim, so a
# held claim BLOCKS. Every request is appended to requests.log, query included.
# (W3324) next_mode says how /next treats exclude=: `ignore` (an older server,
# the default), `honour` (404 when exclude names W9001), or `reject` (422
# whenever exclude= is sent).
REQ_LOG="$TMP_ROOT/requests.log"
NEXT_MODE_FILE="$TMP_ROOT/next_mode"
printf 'ignore' > "$NEXT_MODE_FILE"
cat > "$TMP_ROOT/server.py" << 'PY'
import http.server, json, sys, urllib.parse
log_path, port_path, mode_path = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, code, body):
        raw = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def do_GET(self):
        with open(log_path, "a") as f:
            f.write(self.path + "\n")
        if self.path.startswith("/api/tasks/next"):
            try:
                mode = open(mode_path).read().strip()
            except OSError:
                mode = "ignore"
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            excl = q["exclude"][0].split(",") if "exclude" in q else None
            if excl is not None and mode == "reject":
                return self.reply(422, {"error": "bad exclude"})
            if excl is not None and mode == "honour" and "W9001" in excl:
                return self.reply(404, {"error": "no task"})
            body = {"data": {"identifier": "W9001", "needs_review": False}}
        elif self.path.startswith("/api/tasks/W9000"):
            body = {"data": {"identifier": "W9000", "status": "in_progress",
                             "claim_expires_at": "2099-01-01T00:00:00Z",
                             "completed_by_id": None}}
        else:
            self.send_response(404); self.end_headers(); return
        raw = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(port_path, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 -I "$TMP_ROOT/server.py" "$REQ_LOG" "$TMP_ROOT/port" "$NEXT_MODE_FILE" &
SERVER_PID=$!
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$TMP_ROOT/port" ] && break
  sleep 0.2
done
[ -s "$TMP_ROOT/port" ] || { echo "FATAL: the API stub did not start" >&2; exit 1; }
API_URL="http://127.0.0.1:$(cat "$TMP_ROOT/port")"

NOW=$(date -u +%s)
SID="sess-A"

# --- Fixtures ---
new_project() {
  PROJ=$(mktemp -d "$TMP_ROOT/proj.XXXXXX")
  mkdir -p "$PROJ/.stride"
  # A FAKE token — never the real file.
  printf '# auth\n- **API URL:** `%s`\n- **API Token:** `stride_test_fake_token`\n' \
    "$API_URL" > "$PROJ/.stride_auth.md"
  printf 'ignore' > "$NEXT_MODE_FILE"
}
next_mode() { printf '%s' "$1" > "$NEXT_MODE_FILE"; }
# (W3324) One background_tasks entry, as Claude Code's Stop input carries it.
bt() {          # <agent_type> <status> <id>
  jq -nc --arg a "$1" --arg s "$2" --arg i "$3" \
    '{id:$i, type:"subagent", status:$s, description:"BT-DESCRIPTION-TEXT", agent_type:$a}'
}
# (W3324) A skip-list entry for this session. The harness unsets
# CLAUDE_SESSION_ID, so the helper's session id is the `unknown` sentinel.
skip_entry() {  # <IDENTIFIER> <reason> <recheck-epoch or 0>
  printf 'unknown\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$NOW" >> "$PROJ/.stride/.session-skip"
}
pending_seed() { # <identifier> <agents> <seconds-ago>
  printf '{"identifier":"%s","agents":"%s","since_epoch":%s}\n' "$1" "$2" "$((NOW - $3))" \
    > "$PROJ/.stride/.stop-pending-since.json"
}
mode_file() {   # <session-id>
  printf '{"session_id":"%s","started_at":"2026-12-02T00:00:00Z","source":"command"}\n' "$1" \
    > "$PROJ/.stride/.continuous-mode"
}
waiting_raw() { printf '%s\n' "$1" > "$PROJ/.stride/.continuous-waiting"; }
waiting() {     # <session-id> <mode> [epoch]
  waiting_raw "$(printf '{"session_id":"%s","mode":"%s","recorded_at_epoch":%s}' "$1" "$2" "${3:-$NOW}")"
}
completed() {   # the last lifecycle event was a completion (needs_review false)
  printf '{"identifier":"W8999","needs_review":false,"completed_at":"2026-12-02T00:00:00Z","session_id":"s"}\n' \
    > "$PROJ/.stride/.loop-state.json"
}
held_claim() {  # the env cache says this session holds W9000, and no loop state
  rm -f "$PROJ/.stride/.loop-state.json"
  printf "TASK_IDENTIFIER='W9000'\nTASK_STATUS='in_progress'\n" > "$PROJ/.stride-env-cache"
}

# verdict <stdout> <stderr> <rc> — one word the two halves must agree on.
verdict() {
  if [ "$3" = "2" ]; then
    case "$1" in
      *'still claimed'*) printf 'block-held' ;;
      *'W9001'*) printf 'block-claimable' ;;
      *) printf 'block-other' ;;
    esac
  elif [ "$3" = "0" ]; then
    case "$2" in
      *'stride subagent is still running'*) printf 'subagent-permit' ;;
      *'sanctioned terminal state 1 '*) printf 'state1' ;;
      *'sanctioned terminal state 5 '*) printf 'state5' ;;
      *'this stop is unsanctioned'*) printf 'unsanctioned' ;;
      *'sanctioned terminal state'*) printf 'other-state' ;;
      *) printf 'silent' ;;
    esac
  else
    printf 'rc%s' "$3"
  fi
}

# run_gate <label> <expected-verdict> [payload-session-id] [extra-members] —
# runs both halves. [extra-members] is JSON object members added to the Stop
# payload, e.g. a background_tasks list. Sets SH_OUT/SH_ERR/SH_REQ for the bash
# half and PS_OUT/PS_ERR/PS_REQ for the pwsh half (empty without pwsh); *_REQ
# is the request paths, query included, that half sent.
run_gate() {
  local label="$1" expected="$2" psid="${3:-$SID}" extra="${4:-}" payload rc v n
  payload=$(printf '{"session_id":"%s","hook_event_name":"Stop"%s}' "$psid" "${extra:+,$extra}")
  : > "$REQ_LOG"
  SH_OUT=$(printf '%s' "$payload" | CLAUDE_PROJECT_DIR="$PROJ" bash "$GATE_SH" 2> "$TMP_ROOT/sh.err")
  rc=$?
  SH_ERR=$(cat "$TMP_ROOT/sh.err")
  SH_REQ=$(cat "$REQ_LOG")
  n=$(wc -l < "$REQ_LOG" | tr -d ' ')
  PS_OUT=''; PS_ERR=''; PS_REQ=''
  v=$(verdict "$SH_OUT" "$SH_ERR" "$rc")
  assert_eq "$label [bash]" "$expected" "$v"
  if [ "$HAVE_PWSH" = "yes" ]; then
    # The block counter is per project; reset it so the second half sees the
    # same first refusal the bash half did.
    rm -f "$PROJ/.stride/.stop-gate-blocks"
    # BEFORE_PS re-seeds a fixture the bash half rewrote, so the PowerShell
    # half meets the same input rather than bash's repair of it.
    [ -z "${BEFORE_PS:-}" ] || eval "$BEFORE_PS"
    local ps_rc
    PS_OUT=$(printf '%s' "$payload" | CLAUDE_PROJECT_DIR="$PROJ" pwsh -NoProfile -File "$GATE_PS1" 2> "$TMP_ROOT/ps.err")
    ps_rc=$?
    PS_ERR=$(cat "$TMP_ROOT/ps.err")
    PS_REQ=$(tail -n +"$((n + 1))" "$REQ_LOG")
    assert_eq "$label [pwsh gives the same verdict]" "$v" "$(verdict "$PS_OUT" "$PS_ERR" "$ps_rc")"
  fi
}
# Pass when <text> does (has) or does not (lacks) contain <needle>.
has()   { case "$3" in *"$2"*) pass "$1" ;; *) fail "$1 (no '$2' in '$3')" ;; esac; }
lacks() { case "$3" in *"$2"*) fail "$1 (found '$2' in '$3')" ;; *) pass "$1" ;; esac; }

echo "== Terminal state 5: continuous mode is waiting =="

# 1. Happy path (ready): this session's mode file and waiting record, after a
# completion with a claimable task in Ready. Today that blocks; while waiting
# it must permit, name state 5, and make no API call at all.
new_project; mode_file "$SID"; waiting "$SID" ready; completed
run_gate "permits the stop and names state 5 when this session is waiting" state5
assert_eq "the waiting permit makes no API call" "0" "$(wc -l < "$REQ_LOG" | tr -d ' ')"
case "$SH_OUT$SH_ERR" in
  *claim*) fail "the waiting permit must not suggest a claim" ;;
  *) pass "the waiting permit does not suggest a claim" ;;
esac

# 1b. review mode carries the task id; the gate validates it but never echoes it.
new_project; mode_file "$SID"; completed
waiting_raw "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W7777\",\"recorded_at_epoch\":$NOW}"
run_gate "review-mode waiting record permits under state 5" state5
case "$SH_OUT$SH_ERR" in
  *W7777*) fail "the gate must not echo the waiting record's identifier" ;;
  *) pass "the gate does not echo the waiting record's identifier" ;;
esac

# 1c. ready mode with an explicit null identifier, and no loop state at all
# (the loop went straight to waiting with nothing claimed).
new_project; mode_file "$SID"
waiting_raw "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"identifier\":null,\"recorded_at_epoch\":$NOW}"
run_gate "waiting with no loop state and no held claim permits under state 5" state5

# 2. Another session's records are ignored: today's rule applies.
new_project; mode_file "sess-B"; waiting "sess-B" ready; completed
run_gate "ignores a waiting record whose state file belongs to another session" block-claimable
new_project; mode_file "$SID"; waiting "sess-B" ready; completed
run_gate "ignores a waiting record from another session under this session's mode file" block-claimable

# 3. Continuous mode off: the waiting record alone changes nothing. Covers the
# edge case of a waiting record left after the user deleted the state file.
new_project; waiting "$SID" ready; completed
run_gate "keeps today's behaviour when continuous mode is off" block-claimable
new_project; waiting "$SID" ready; held_claim
run_gate "a held claim with a waiting record and no mode file still blocks" block-held

# 3b. Both a held claim and a valid waiting record: the held claim wins.
new_project; mode_file "$SID"; waiting "$SID" ready; held_claim
run_gate "a held claim outranks this session's waiting record" block-held

# 4. Malformed records are reported as unsanctioned stops, never a crash.
for _bad in \
  'not json at all' \
  '["a","list"]' \
  "{\"session_id\":\"$SID\",\"mode\":\"sleeping\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W1;rm\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"review\",\"identifier\":\"W1\\n\",\"recorded_at_epoch\":$NOW}" \
  "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"recorded_at_epoch\":\"$NOW\"}" \
  "{\"session_id\":\"$SID\",\"mode\":\"ready\",\"recorded_at_epoch\":1.5}" \
  "{\"mode\":\"ready\",\"recorded_at_epoch\":$NOW}"; do
  new_project; mode_file "$SID"; completed; waiting_raw "$_bad"
  run_gate "a waiting record that does not parse is reported as an unsanctioned stop, not a crash: $_bad" unsanctioned
done
case "$SH_ERR" in
  *continuous-waiting*) pass "the unsanctioned report names the waiting record" ;;
  *) fail "the unsanctioned report names the waiting record (got '$SH_ERR')" ;;
esac
new_project; mode_file "$SID"; waiting_raw 'not json'; held_claim
run_gate "a malformed waiting record never overrides a held claim" block-held

# 5. The `unknown` sentinel: honoured only while the waiting record is fresh.
new_project; mode_file unknown; waiting unknown ready; completed
run_gate "unknown session: a fresh waiting record permits under state 5" state5
new_project; mode_file unknown; waiting unknown ready "$((NOW - 1000))"; completed
run_gate "unknown session: a stale waiting record is ignored" block-claimable

# 6. Read-only: the gate never deletes either file, ours or another session's.
new_project; mode_file "sess-B"; waiting "sess-B" ready; completed
run_gate "foreign records (read-only check)" block-claimable
if [ -f "$PROJ/.stride/.continuous-mode" ] && [ -f "$PROJ/.stride/.continuous-waiting" ]; then
  pass "the gate leaves another session's files in place"
else
  fail "the gate leaves another session's files in place"
fi

echo
echo "== W3324: a running task runner and the session skip list =="

RUNNER="\"background_tasks\":[$(bt stride:task-runner running r1)]"

# A. Boundary: with no runner and no skip list, today's behaviour exactly.
L="unfollowed completion still blocks with no runner and no skip"
new_project; completed
run_gate "$L" block-claimable
lacks "$L: sends no exclude=" "exclude=" "$SH_REQ$PS_REQ"
[ -e "$PROJ/.stride/.stop-pending-since.json" ] \
  && fail "$L: writes no wait record" || pass "$L: writes no wait record"
new_project; completed
run_gate "$L: an empty background_tasks list" block-claimable "$SID" '"background_tasks":[]'

# B. Concurrency: a running stride:task-runner defers the block, with no API call.
L="unfollowed completion does not block while a task runner is running"
new_project; completed
run_gate "$L" subagent-permit "$SID" "$RUNNER"
assert_eq "$L: makes no API call" "" "$SH_REQ$PS_REQ"
has "$L: names the runner" "stride:task-runner (r1)" "$SH_ERR"
has "$L: names the completed task" "W8999 completed with no claim after it" "$SH_ERR"
lacks "$L: pushes no claim" "Claim it" "$SH_OUT$SH_ERR$PS_OUT$PS_ERR"
[ -e "$PROJ/.stride/.stop-gate-blocks" ] \
  && fail "$L: spends no re-block budget" || pass "$L: spends no re-block budget"
assert_eq "$L: records the wait for the completed task" "W8999 r1" \
  "$(jq -r '"\(.identifier) \(.agents)"' "$PROJ/.stride/.stop-pending-since.json" 2>/dev/null)"
# Controls: each still blocks.
new_project; completed
run_gate "$L: control, the runner has finished" block-claimable "$SID" \
  "\"background_tasks\":[$(bt stride:task-runner completed r1)]"
new_project; completed
run_gate "$L: control, a non-stride agent" block-claimable "$SID" \
  "\"background_tasks\":[$(bt general-purpose running g1)]"
new_project; completed; pending_seed W8999 r1 3600
run_gate "$L: control, a wait past its window is treated as hung" block-claimable "$SID" "$RUNNER"
has "$L: and says it is hung" "treating it as hung" "$SH_ERR"
new_project; completed; pending_seed W8999 r1 60
run_gate "$L: a wait inside its window continues" subagent-permit "$SID" "$RUNNER"
assert_eq "$L: and keeps its start" "$((NOW - 60))" \
  "$(jq -r '.since_epoch' "$PROJ/.stride/.stop-pending-since.json" 2>/dev/null)"
# A since_epoch later than now (a clock stepped back) is a fresh wait, never
# "hung": the gate must not push a claim while the runner is still listed.
new_project; completed; pending_seed W8999 r1 -5000
BEFORE_PS='pending_seed W8999 r1 -5000' \
  run_gate "$L: a wait recorded in the future starts afresh" subagent-permit "$SID" "$RUNNER"
lacks "$L: and is not called hung" "treating it as hung" "$SH_ERR$PS_ERR"
[ "$(jq -r '.since_epoch' "$PROJ/.stride/.stop-pending-since.json" 2>/dev/null)" -le "$(date -u +%s)" ] \
  && pass "$L: and the record is rewritten to now" || fail "$L: and the record is rewritten to now"
# Exact matches on both halves: an allowed type with an ignorable code point
# (NUL, zero-width space, soft hyphen) is not a stride agent, in bash or pwsh.
for _odd in 'stride:task-runner\u0000' 'stride:task-runner\u200b' 'stride:task-\u00adrunner'; do
  new_project; completed
  run_gate "$L: control, an agent type with an ignorable character ($_odd)" block-claimable "$SID" \
    "\"background_tasks\":[{\"id\":\"n1\",\"type\":\"subagent\",\"status\":\"running\",\"agent_type\":\"$_odd\"}]"
done
new_project; completed
run_gate "$L: control, a task type with an ignorable character" block-claimable "$SID" \
  '"background_tasks":[{"id":"n1","type":"sub\u00adagent","status":"running","agent_type":"stride:task-runner"}]'
new_project; completed
run_gate "$L: control, a status with an ignorable character" block-claimable "$SID" \
  '"background_tasks":[{"id":"n1","type":"subagent","status":"run\u00adning","agent_type":"stride:task-runner"}]'
new_project; completed; pending_seed W9000 r1 3600
run_gate "$L: a held-claim record for another task starts a new window" subagent-permit "$SID" "$RUNNER"
assert_eq "$L: and the record now names the completed task" "W8999" \
  "$(jq -r '.identifier' "$PROJ/.stride/.stop-pending-since.json" 2>/dev/null)"
new_project; completed; pending_seed W8999 r1 60
run_gate "$L: control, nothing running clears the record and blocks" block-claimable "$SID" '"background_tasks":[]'
[ -e "$PROJ/.stride/.stop-pending-since.json" ] \
  && fail "$L: the record is cleared" || pass "$L: the record is cleared"
new_project; completed; mkdir -p "$PROJ/.stride/.stop-pending-since.json"
run_gate "$L: control, an unrecordable wait blocks" block-claimable "$SID" "$RUNNER"
has "$L: and says the wait could not be recorded" "could not be recorded" "$SH_ERR"
new_project
printf '{"identifier":"W8999","needs_review":true,"completed_at":"2026-12-02T00:00:00Z","session_id":"s"}\n' \
  > "$PROJ/.stride/.loop-state.json"
run_gate "$L: state 2 still outranks it" other-state "$SID" "$RUNNER"
has "$L: and names state 2" "state 2" "$SH_ERR"

# C. Contract: a skipped task is never named claimable, whatever the server does.
L="a skipped task is not reported claimable"
new_project; completed; skip_entry W9001 failed 0
run_gate "$L" state1
has "$L: sends the skip list as exclude=" "exclude=W9001" "$SH_REQ"
lacks "$L: never names it claimable" "Claim it" "$SH_OUT$SH_ERR$PS_OUT$PS_ERR"
lacks "$L: never names it at all" "W9001" "$SH_OUT$SH_ERR$PS_OUT$PS_ERR"
new_project; completed; skip_entry W9001 failed 0; next_mode honour
run_gate "$L: a server that honours exclude= answers 404" state1
new_project; completed; skip_entry W9001 failed 0; next_mode reject
run_gate "$L: a server that refuses exclude= is asked once more without it" state1
assert_eq "$L: two requests on that path" "2" "$(printf '%s\n' "$SH_REQ" | grep -c .)"
has "$L: the first carries exclude=" "exclude=W9001" "$(printf '%s\n' "$SH_REQ" | head -n 1)"
lacks "$L: the retry carries none" "exclude=" "$(printf '%s\n' "$SH_REQ" | tail -n 1)"
new_project; completed; skip_entry W9001 waiting_external "$((NOW - 10))"
run_gate "$L: an entry past its recheck time is claimable again" block-claimable
lacks "$L: and is not excluded" "exclude=" "$SH_REQ"
new_project; completed; skip_entry W1234 failed 0
run_gate "$L: another skipped task does not hide this one" block-claimable
has "$L: and only that one is excluded" "exclude=W1234" "$SH_REQ"
new_project; completed; printf 'unknown\tw9001\tfailed\t0\t%s\n' "$NOW" > "$PROJ/.stride/.session-skip"
run_gate "$L: a lower-case entry matches the server's identifier" state1

# D. Error: a malformed skip file is ignored line by line, never a crash.
L="a malformed skip file does not crash the gate"
for _bad in \
  'not a skip file' \
  "unknown	W9001	failed	0" \
  "sess-Z	W9001	failed	0	$NOW" \
  "unknown	W9001	bogus	0	$NOW" \
  "unknown	W1;rm	failed	0	$NOW" \
  "unknown	W9001	failed	soon	$NOW" \
  ''; do
  new_project; completed; printf '%s\n' "$_bad" > "$PROJ/.stride/.session-skip"
  run_gate "$L: $_bad" block-claimable
  lacks "$L: sends no exclude= for: $_bad" "exclude=" "$SH_REQ$PS_REQ"
done
new_project; completed; printf 'unknown\tW9001\tfailed\t0\t%s\r\n\001\377\n' "$NOW" > "$PROJ/.stride/.session-skip"
# The CRLF entry is well formed apart from its line ending, so it still counts;
# the binary line beside it is ignored.
run_gate "$L: CRLF and binary bytes" state1
new_project; completed; mkdir -p "$PROJ/.stride/.session-skip"
run_gate "$L: a directory at its path" block-claimable
if [ "$(id -u)" != "0" ]; then
  new_project; completed; skip_entry W9001 failed 0; chmod 000 "$PROJ/.stride/.session-skip"
  run_gate "$L: an unreadable file" block-claimable
  chmod 600 "$PROJ/.stride/.session-skip"
fi

# E. Lifecycle / wiring: both halves reach the same verdict AND send the same
# requests on the same fixtures. run_gate already compares the verdicts.
L="the PowerShell gate agrees with the bash gate on the same fixtures"
if [ "$HAVE_PWSH" = "yes" ]; then
  new_project; completed
  run_gate "$L: plain" block-claimable
  assert_eq "$L: plain, same requests" "$SH_REQ" "$PS_REQ"
  new_project; completed
  run_gate "$L: runner" subagent-permit "$SID" "$RUNNER"
  assert_eq "$L: runner, same requests" "$SH_REQ" "$PS_REQ"
  new_project; completed; skip_entry W9001 failed 0
  run_gate "$L: skipped, older server" state1
  assert_eq "$L: skipped, older server, same requests" "$SH_REQ" "$PS_REQ"
  new_project; completed; skip_entry W9001 failed 0; skip_entry W77 abandoned 0; next_mode reject
  run_gate "$L: skipped, exclude refused" state1
  assert_eq "$L: skipped, exclude refused, same requests" "$SH_REQ" "$PS_REQ"
  new_project; completed; printf 'garbage\n' > "$PROJ/.stride/.session-skip"
  run_gate "$L: malformed" block-claimable
  assert_eq "$L: malformed, same requests" "$SH_REQ" "$PS_REQ"
else
  echo "(pwsh not installed: $L skipped)"
fi

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$HAVE_PWSH" = "yes" ] || echo "(pwsh not installed: the PowerShell parity half was skipped)"
[ "$FAIL" -eq 0 ]
