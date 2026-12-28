#!/usr/bin/env bash
# stride-stop-gate.sh — Stop gate: refuses to end a session while a claimable
# Stride task remains.
#
# This converts "the agent should claim the next task" from prose into a
# mechanism. A rule an agent can simply not follow is not a rule; a Stop hook
# that refuses the stop is. The evidence it reads is written by the completion
# path in stride-hook.sh (W2123) and cleared by the very next claim, so the
# state machine resolves itself: block -> agent claims -> claim clears the
# state -> the next stop is permitted.
#
# INPUT CONTRACT — two files, and they carry different weight.
# .stride-env-cache is a POINTER, never a fact: its TASK_IDENTIFIER survives a
# completion, an unclaim, and the session that wrote it, and a claim whose
# response did not parse leaves the PREVIOUS task's values in place. It is used
# only to decide whether to ask the server, and the server's answer is the fact.
#
# $CLAUDE_PROJECT_DIR/.stride/.loop-state.json, written on a
# successful completion and cleared on ANY claim. Exactly four keys:
#   {"identifier":"W123","needs_review":false,"completed_at":"<ISO8601-Z>","session_id":"<id>"}
# Its presence means: a completion happened and no claim has followed it yet.
# Its ABSENCE means there is nothing to gate on, which is the common case and
# the cheapest path through this script — one file test and no network.
#
# BLOCK CONDITIONS (two, and mutually exclusive). The loop-state file's
# presence selects which applies, so at most ONE API call is made on any path
# but one: a server that refuses exclude= with a 422 is asked once more
# without it (W3324).
#   1. UNFOLLOWED COMPLETION — the loop-state file exists AND its needs_review
#      is the JSON boolean false AND GET /api/tasks/next answers 200 with a
#      non-empty .data.identifier.
#      (W3324) Not while the Stop input lists a RUNNING stride agent or Plan
#      agent — a dispatcher's stride:task-runner above all — under the same
#      window and record as condition 2's W2255 exemption. And never for a
#      task on this session's skip list (.stride/.session-skip, read only
#      through stride-skip-list.sh): its live entries go out as exclude=, and
#      an answer naming one of them anyway is state 1, never a block.
#   2. HELD CLAIM (W2178) — the loop-state file does NOT exist AND
#      .stride-env-cache names an identifier-shaped TASK_IDENTIFIER with
#      TASK_STATUS='in_progress' AND GET /api/tasks/:id?fields=... answers 200
#      for that same task with status in_progress, a null completed_by_id, and
#      a claim_expires_at still in the future.
#      (W2255) Not when the Stop input's background_tasks lists a RUNNING
#      stride agent or Plan agent, for at most STOP_PENDING_MAX_SECS per wait:
#      that stop is the agent waiting for its own subagent.
#   Condition 2 exists because loop state is written only by a COMPLETION, so a
#   session that claims a task and stops before finishing it was invisible to
#   condition 1 — the most damaging stop of all, and the one actually observed.
#
# PERMIT — everything else, without exception. Named, because "fails open" is
# a claim that has to be discharged case by case:
#   - no loop-state file, or it is unreadable/unparseable/malformed
#   - needs_review is true, absent, null, or not a boolean
#   - no jq, no curl, no API URL, no API token
#   - transport failure, DNS failure, connect timeout, read timeout
#   - any non-200 status. NOTE an empty Ready queue answers **404**, not a 200
#     with empty data — verified against the live API — so "no task available"
#     and "non-200" are the same wire event and both permit here.
#   - a 200 whose body is not JSON, or carries no usable identifier
#   - the re-block guard's budget is spent, or its own state cannot be written
#   and, for the unfollowed-completion condition specifically (W3324):
#   - a stride subagent is still running, inside its STOP_PENDING_MAX_SECS wait
#   - the next task is on this session's skip list
#   and, for the held-claim condition specifically:
#   - no .stride-env-cache, or no identifier-shaped TASK_IDENTIFIER in it, or a
#     TASK_IDENTIFIER of `.` or `..`, or TASK_STATUS is not 'in_progress'
#     (these four are the silent, zero-call path taken on nearly every stop)
#   - the held task is not in_progress, or carries a completed_by_id, or its
#     claim has expired, or it records no usable expiry
#   - the API answers for a different task than the one asked about
#
# The harness helps: only exit 2 blocks. A timeout, a crash, a non-zero exit,
# or malformed stdout all permit the stop. Every permit path below is still
# written and tested explicitly rather than left to that accident.
#
# EXIT 2 IS THE LOAD-BEARING MECHANISM. The JSON object on stdout is
# best-effort enrichment: the published docs show more than one Stop output
# shape and none is clearly current, so this emits one object carrying both
# spellings. Unknown keys are ignored, and if the object is ignored entirely
# the exit code still blocks and stderr still carries the reason.
#
# Registered for `Stop` ONLY, never `SubagentStop`. A subagent has no Stride
# loop of its own, and blocking one on its parent's loop state would wedge work
# that can never clear the gate.
#
# Never echoes the token. It is read by resolve_stride_api_token, reaches
# exactly one place — curl's Authorization header, on stdin and never in its
# arguments, where other local users could read it (D599) — and is never
# logged, exported, or interpolated into any message.
#
# Exit codes:
#   0 — stop permitted
#   2 — stop blocked (Claude Code interprets exit 2 from Stop as a block)

set -uo pipefail

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-.}"
# (D600) A .stride that is a link is never used: below a file, no path exists.
STRIDE_DIR="$PROJECT_DIR/.stride"
[ -L "$STRIDE_DIR" ] && STRIDE_DIR=/dev/null/.stride
LOOP_STATE_FILE="$STRIDE_DIR/.loop-state.json"
BLOCK_COUNTER_FILE="$STRIDE_DIR/.stop-gate-blocks"
# (W2125) The record carrying the two terminal states that cannot be derived —
# an explicit user halt, and an unrecoverable error. States 1 and 2 need no
# file: they already follow from the loop-state file plus the API. The full
# contract is in skills/stride-workflow/terminal-states.md.
TERMINAL_STATE_FILE="$STRIDE_DIR/.terminal-state.json"
# (W2178) Written only by stride-hook.sh, and read here as a POINTER, never as
# a fact: its TASK_IDENTIFIER survives a completion, an unclaim, and the session
# that wrote it, and a claim whose response did not parse leaves the PREVIOUS
# task's values in place. The live task is the fact. NEVER sourced -- it carries
# server-controlled values, and this gate parses one line rather than executing
# a file.
ENV_CACHE_FILE="$PROJECT_DIR/.stride-env-cache"
# (W2255) When a held-claim stop was first permitted for a pending subagent, and
# how long such a wait may last before the gate treats the subagent as hung.
STOP_PENDING_FILE="$STRIDE_DIR/.stop-pending-since.json"
STOP_PENDING_MAX_SECS=1800
# (W3324) The session's skip list, read only through stride-skip-list.sh, which
# validates every identifier. A task on it is never named claimable here.
SKIP_FILE="$STRIDE_DIR/.session-skip"

# Writes stdin to the state file $1 through a temporary file and a rename, so a
# link there is replaced, never written through.
stride_state_write() {
  local _sw_tmp
  mkdir -p "$STRIDE_DIR" 2>/dev/null || return 1
  _sw_tmp=$(mktemp "$STRIDE_DIR/state.XXXXXX" 2>/dev/null) || return 1
  [ -L "$1" ] && rm -f "$1" 2>/dev/null
  if cat > "$_sw_tmp" 2>/dev/null && [ ! -L "$1" ] && [ ! -d "$1" ] && mv -f "$_sw_tmp" "$1" 2>/dev/null; then
    return 0
  fi
  rm -f "$_sw_tmp" 2>/dev/null
  return 1
}
# The helper sits beside this script. Parameter expansion, not dirname: nothing
# at top level may run an external command before the jq check below, which
# permits silently on a host missing tools (34u).
case "$0" in
  */*) SKIP_HELPER="${0%/*}/stride-skip-list.sh" ;;
  *) SKIP_HELPER="./stride-skip-list.sh" ;;
esac

# How many times this gate will refuse ONE unresolved state before letting the
# session go. The intended path needs exactly one block — the claim or the
# completion that follows clears the state — so 2 leaves a single block of
# margin for a benign second stop without ever feeling like a wedge to someone
# who genuinely wants to leave. Wedging a session is strictly worse than
# missing a gate.
#
# (W2179) EXAMINED AND DELIBERATELY UNCHANGED, because the goal that added the
# second block condition also raised a stronger requirement — the loop must
# continue until no claimable task remains — and that reads at first as being
# in tension with a budget that yields at all. It is a smaller tension than it
# looks, for two reasons that are worth stating rather than rediscovering.
#
# FIRST, THE BUDGET IS PER-STATE, NOT PER-SESSION. read_block_count keys on the
# completed identifier, or on `held:<identifier>`, and the counter file holds
# one line — so a different key reads as zero and a NEW completion or a NEW
# claim gets a fresh budget. "Refuses twice then yields" is a statement about
# one unresolved state, never a session-wide allowance of two early stops. To
# keep stopping early an agent would have to keep resolving states, which is to
# say keep making progress, which is what the requirement actually wants.
#
# SECOND, THE BUDGET HAS NEVER BEEN WHAT FAILED. Every early stop this goal was
# filed for was the gate BLIND, not the gate out of budget: a completion whose
# response was redirected away so no loop state was written, and a claim
# abandoned mid-task where no loop state exists yet at all. In both the gate
# permitted on the FIRST attempt with a full budget, so no larger budget would
# have refused either. The requirement is served by making the gate SEE more
# stops — which the sibling tasks did — not by making it refuse the same
# visible stop more times.
#
# THE RISK ACCEPTED, NAMED: with 2, a fully working gate still permits an early
# stop on the third attempt against one state it can see. An agent determined
# to stop early on a state the gate sees can therefore do it. That is accepted,
# because the alternative costs more than it buys: a large or unbounded budget
# makes a genuinely stuck session expensive to leave, and an agent willing to
# spend three refusals is equally willing to set STRIDE_ALLOW_STOP=1 — which
# works against either condition, unlike deleting the loop-state file; see the
# note below — so a bigger number only penalises the honest case. A
# budget that only a cooperative agent respects gains nothing from being
# larger. There are in fact THREE documented ways out, not two, and the third
# falls straight out of the validation below rather than being designed:
# STRIDE_STOP_GATE_MAX_BLOCKS=0 is a valid unsigned integer, so it is honoured,
# and it disables the gate outright — verified, it permits on the first attempt.
# Anyone who wants the gate off has a numeric way to say so, which is a better
# outcome than the `=off` attempt this validation exists to catch.
#
# The hatches are NOT interchangeable across the two conditions, and saying
# otherwise would send a stuck user to a no-op. STRIDE_ALLOW_STOP=1 and
# MAX_BLOCKS=0 work against either. Deleting the loop-state file frees an
# unfollowed completion only — a held claim is blocked precisely BECAUSE that
# file is absent, so deleting it is inert there. A held claim is freed by
# resolving it (complete, or unclaim, which is what its block message names) or
# by removing the .stride-env-cache pointer this condition reads.
#
# THE ALTERNATIVE DECLINED: making the budget conditional on which condition
# fired, with more refusals for a held claim than for an unfollowed completion.
# Declined because the held-claim case is the one that already self-heals — the
# claim expires and the task returns to the queue — so its cost is bounded
# without extra refusals, while an unfollowed completion has by definition
# already recorded its work. Neither is the shape that needs more insistence,
# and a per-condition budget would add a second number to reason about for no
# behaviour anyone wanted.
STOP_GATE_MAX_BLOCKS=2
# VALIDATE THE OVERRIDE, or it becomes the wedge this guard exists to prevent.
# An unvalidated value reaches `[ "$n" -gt "$MAX" ]`, where a non-numeric right
# operand makes `[` ERROR with status 2; the `if` reads that as false and the
# gate blocks EVERY time, unbounded. The reachable path is not exotic — someone
# trying to turn the gate off with STRIDE_STOP_GATE_MAX_BLOCKS=off would get a
# permanently unstoppable session, the precise opposite of their intent. Only
# an unsigned decimal integer is honoured; anything else keeps the default.
# (The PowerShell half has always guarded this with [int]::TryParse.)
# The length bound is not cosmetic: an all-digit value at or above 2^63 passes
# a charset check and then makes `[ -gt ]` error, which reads as false and
# blocks unboundedly — the same wedge, reached by someone RAISING the budget
# instead of disabling it. Nine digits keeps every accepted value far inside
# integer range, and no real budget approaches it.
case "${STRIDE_STOP_GATE_MAX_BLOCKS:-}" in
  '') ;;
  *[!0-9]*) ;;
  *) [ "${#STRIDE_STOP_GATE_MAX_BLOCKS}" -le 9 ] \
       && STOP_GATE_MAX_BLOCKS="$STRIDE_STOP_GATE_MAX_BLOCKS" ;;
esac

# --- Platform detection: delegate to PowerShell on native Windows ---
#
# DELIBERATE DIVERGENCE from stride-skill-gate.sh:29-47, whose equivalent
# branches exit 2. Copied verbatim into a Stop hook, "the .ps1 is missing" or
# "powershell.exe is missing" would become an unconditional, permanent,
# UNCOUNTED block of every stop on that machine — the re-block guard below
# never runs, so nothing could bound it. For a Stop gate, a broken delegation
# must permit.
_delegate_to_ps1=false
if [ -z "${OSTYPE:-}" ] && [ -n "${COMSPEC:-}" ]; then
  _delegate_to_ps1=true
fi

if [ "$_delegate_to_ps1" = "true" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  PS1_SCRIPT="$SCRIPT_DIR/stride-stop-gate.ps1"
  if [ ! -f "$PS1_SCRIPT" ]; then
    printf 'stride-stop-gate: Windows detected but stride-stop-gate.ps1 not found at %s; permitting the stop\n' \
      "$PS1_SCRIPT" >&2
    exit 0
  fi
  if ! command -v powershell.exe > /dev/null 2>&1; then
    printf 'stride-stop-gate: Windows detected but powershell.exe not found in PATH; permitting the stop\n' >&2
    exit 0
  fi
  exec powershell.exe -ExecutionPolicy Bypass -File "$PS1_SCRIPT"
fi

# --- Permit messages ---
# The gate speaks only when it had something to gate on. The quiet paths — no
# jq, a re-firing stop, and above all the no-loop-state case, which fires on
# every Stop event in any project — stay silent; a line on each of those would
# put gate chatter on every stop in the repo and train a reader to ignore the
# one channel that carries the state.
permit_state() {
  printf 'stride-stop-gate: permitting the stop under sanctioned terminal state %s\n' "$1" >&2
  exit 0
}

# A stop that fits none of the five is not filed under a further state — it is
# reported as what it is. The gate still permits (it fails open by design), but
# an unsanctioned stop becomes visible rather than invisible, which is the
# entire point of enumerating the states.
permit_undetermined() {
  printf 'stride-stop-gate: permitting the stop, but no sanctioned terminal state could be determined (%s) — this stop is unsanctioned\n' "$1" >&2
  exit 0
}

# --- Escape hatch ---
# No weaker than what the agent could already do by deleting the loop-state
# file; documented so a human who wants out has a stated way rather than a
# discovered one.
if [ "${STRIDE_ALLOW_STOP:-}" = "1" ]; then
  # Named rather than silent: it fires only when a human deliberately set the
  # variable, so there is no noise cost, and "the override was used and no
  # sanctioned state was established" is exactly what the record should show.
  permit_undetermined "STRIDE_ALLOW_STOP=1 was set"
fi

# (D599) curl's options that keep a request to this computer out of a proxy,
# for an http address only: the resolvers let http through for this computer
# alone, and --noproxy would replace the user's own no_proxy list for https.
# Used unquoted, so that it adds two arguments or none.
stride_no_proxy() {
  case "$1" in http://*) printf '%s' '--noproxy localhost,127.0.0.1' ;; esac
}

# Resolvers of this script's own rather than stride-hook.sh's sourced: sourcing
# that file would execute 6,000 lines of file-scope code on every Stop event.
# Both functions are pure and stable.
# (D599) The same rules as that file's stride_heartbeat_auth_url and
# stride_heartbeat_auth_token: https, or plain http to this computer only, and
# characters that cannot start a new header line. Anything else prints nothing.
resolve_stride_api_url() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _url=""
  [ -f "$_auth" ] || return 0
  _url=$(grep -E '\*\*API URL:\*\*' "$_auth" 2>/dev/null | grep -oE '`https?://[^`]*|https?://[^`<>)"[:space:]]+' | head -n 1 | tr -d '`' || true)
  _url=${_url%/}
  printf '%s' "$_url" | grep -qE '^(https://[A-Za-z0-9._:-]+|http://(localhost|127\.0\.0\.1)(:[0-9]+)?)(/[A-Za-z0-9._/-]*)?$' || return 0
  printf '%s' "$_url"
}

# The production `**API Token:**` line, deliberately NOT `**Local API Token:**`
# (the pattern does not match the longer label). Prints the token; never logs it.
resolve_stride_api_token() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _tok=""
  [ -f "$_auth" ] || return 0
  _tok=$(grep -E '\*\*API Token:\*\*' "$_auth" 2>/dev/null | grep -oE '`[^`]+`' | head -n 1 | tr -d '`' || true)
  case "$_tok" in
    '' | *[!A-Za-z0-9._~+/=-]*) return 0 ;;
  esac
  printf '%s' "$_tok"
}

# --- Counter helpers ---
# Plain text, one line, "<identifier> <count>". Not JSON: the read then needs
# no parser, and any corruption reads as a fresh count rather than an error.
reset_block_counter() {
  rm -f "$BLOCK_COUNTER_FILE" 2>/dev/null || true
}

# Blocks recorded so far for THIS completion. Keyed on the loop-state
# identifier — the task just completed — and NOT on the claimable task's
# identifier, which can change between attempts when another agent takes the
# head of the queue. Keying on that would silently reset the count and restore
# the unbounded loop this guard exists to prevent.
read_block_count() {
  local _key="$1" _line _stored_key _stored_count
  [ -f "$BLOCK_COUNTER_FILE" ] || { printf '0'; return 0; }
  _line=$(cat "$BLOCK_COUNTER_FILE" 2>/dev/null || printf '')
  _stored_key="${_line%% *}"
  _stored_count="${_line##* }"
  [ "$_stored_key" = "$_key" ] || { printf '0'; return 0; }
  case "$_stored_count" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%s' "$_stored_count" ;;
  esac
}

# --- Block emitter ---
# ONE JSON document on stdout. Two concatenated documents fail a strict parse,
# which this repo has already been bitten by (D238), so the two candidate Stop
# shapes are carried as sibling keys of a single object rather than as two.
emit_block() {
  local _reason="$1"
  # Carries BOTH documented spellings as sibling keys of ONE object: the
  # current hookSpecificOutput form, and the legacy {"decision":"block",
  # "reason":...} pair that Anthropic's own reference stop hook still emits. A
  # harness honouring only the legacy names would otherwise get the block (from
  # exit 2) without the reason text, which is the one thing this object exists
  # to deliver. Unknown keys are ignored, so carrying both costs nothing.
  jq -nc --arg r "$_reason" \
    '{decision: "block",
      reason: $r,
      systemMessage: $r,
      hookSpecificOutput: {hookEventName: "Stop",
                           permissionDecision: "deny",
                           permissionDecisionReason: $r}}'
  printf 'stride-stop-gate: %s\n' "$_reason" >&2
  exit 2
}

# --- A running stride subagent defers the gate (W2255, W3324) ---
# permit_if_subagent_running <ident> <clause> exits 0 with a permit when the
# Stop input lists a running stride subagent and its wait is inside its window;
# otherwise it returns and the caller applies the gate. <clause> completes the
# permit sentence: "still holds a claim" or "completed with no claim after it".
permit_if_subagent_running() {
  local _ident="$1" _clause="$2" _pending _pending_ids _now _since _recorded _waited
  # (W2255, W3324) A stride subagent is still running for <ident>: the claim it
  # holds (the held-claim branch) or the task it just completed (the
  # unfollowed-completion branch). One check serves both branches, so they can
  # never disagree about what counts as a running stride subagent.
  # Claude Code's Stop input carries `background_tasks` -- measured on 2.1.287:
  # each running subagent appears as {id, type: "subagent", status: "running",
  # agent_type}, and the list is empty once it finishes. The agent's turn ended
  # to wait for it, and its completion notification re-invokes the agent, which
  # meets this gate again. Two bounds keep this from becoming an escape:
  #   - only the exact agent types stride dispatches count (plus the generic
  #     Plan agent its planner step uses), compared as whole strings, never a
  #     prefix -- the list cannot say which task an agent serves, so the type
  #     is the only identity it carries;
  #   - a WAIT is bounded in time. A wait is one identifier (the held claim,
  #     or the completed task) plus one set of pending agent ids; both branches
  #     share the one record, so a different identifier starts a new window. Its first permit records {identifier, agents,
  #     since_epoch} -- identifiers and an integer, nothing else -- in
  #     .stride/.stop-pending-since.json, and permits stop once that wait passes
  #     STOP_PENDING_MAX_SECS, so a subagent that hangs while still reported
  #     running cannot hold the gate open. A different set of pending agents
  #     (the reviewer after the explorer) is a new wait with its own window, and
  #     any stop with nothing pending clears the record. If the record cannot be
  #     written, the gate does not permit: it falls through to the counted block.
  # Parsing is strict on purpose (arrays only, string fields, exact matches):
  # the bash and PowerShell halves must agree on every malformed shape, and
  # every malformed shape falls through to the block below. Only the type and
  # id are printed, never the agent's description.
  _pending=$(printf '%s' "$INPUT" | jq -r '
    try ([ (.background_tasks | if type == "array" then .[] else empty end) | objects
           | select((.type | type) == "string" and .type == "subagent")
           | select((.status | type) == "string" and .status == "running")
           | select((.id | type) == "string" and (.id | test("\\A[A-Za-z0-9_-]{1,64}\\z")))
           | select(.agent_type as $a | ($a | type) == "string"
                    and ([ "stride:task-explorer", "stride:task-reviewer", "stride:task-decomposer",
                           "stride:task-enricher", "stride:task-runner", "stride:hook-diagnostician",
                           "stride-security-review:security-reviewer",
                           "stride-exploratory-testing:explorer",
                           "stride-exploratory-testing:charter-generator", "Plan" ] | index([$a])) != null)
           | [.agent_type, .id] ]
         | if length == 0 then "" else
             ((map("\(.[0]) (\(.[1]))") | join(", ")) + "\t" + (map(.[1]) | sort | join(","))) end)
    catch ""' 2>/dev/null || printf '')
  if [ -n "$_pending" ]; then
    _pending_ids=${_pending#*$'\t'}
    _pending=${_pending%%$'\t'*}
    _now=$(date -u +%s)
    # A since_epoch later than now (a clock stepped back, a hand edit) is no
    # record at all: it starts a fresh wait rather than reading as hung (W3324).
    _since=$(jq -r --arg id "$_ident" --arg ag "$_pending_ids" --argjson now "$_now" '
      try (if type == "object" and .identifier == $id and .agents == $ag
              and ((.since_epoch | type) == "number") and .since_epoch >= 0
              and .since_epoch <= $now
              and .since_epoch == (.since_epoch | floor)
           then .since_epoch else empty end) catch empty' "$STOP_PENDING_FILE" 2>/dev/null || printf '')
    _recorded=1
    case "$_since" in ( '' | *[!0-9]* )
      _since=$_now; _recorded=0
      if [ -e "$STOP_PENDING_FILE" ] && [ ! -f "$STOP_PENDING_FILE" ]; then :
      elif jq -nc --arg id "$_ident" --arg ag "$_pending_ids" --argjson e "$_now" \
             '{identifier: $id, agents: $ag, since_epoch: $e}' 2>/dev/null \
           | stride_state_write "$STOP_PENDING_FILE"; then
        _recorded=1
      fi ;;
    esac
    _waited=$((_now - _since))
    if [ "$_recorded" -ne 1 ]; then
      printf 'stride-stop-gate: a stride subagent is running for %s, but its wait could not be recorded, so it cannot be time-bounded; applying the gate\n' "$_ident" >&2
    elif [ "$_waited" -ge 0 ] && [ "$_waited" -le "$STOP_PENDING_MAX_SECS" ]; then
      printf 'stride-stop-gate: permitting the stop: %s %s and a stride subagent is still running: %s. Its completion re-invokes the session, and this gate applies again then.\n' "$_ident" "$_clause" "$_pending" >&2
      exit 0
    else
      printf 'stride-stop-gate: a stride subagent has been pending for %s for over %s seconds; treating it as hung and applying the gate\n' "$_ident" "$STOP_PENDING_MAX_SECS" >&2
    fi
  else
    rm -f "$STOP_PENDING_FILE" 2>/dev/null
  fi
}

# --- Read the Stop payload ---
INPUT=$(cat 2>/dev/null || printf '')

command -v jq > /dev/null 2>&1 || exit 0

# Defensive read of stop_hook_active: in the versions that send it, it marks a
# Stop that is re-firing after this hook's own block, and honouring it avoids a
# loop the harness already knows about. It is NOT in the current published
# schema, so it is read as a bonus and never depended on — the counter below is
# the actual guarantee.
if [ -n "$INPUT" ] \
  && printf '%s' "$INPUT" | jq -e 'try (.stop_hook_active == true) catch false' > /dev/null 2>&1; then
  exit 0
fi

# --- Terminal states 3 and 4, from the recorded file (W2125) ---
# Deliberately BEFORE the loop-state test: a user halt and an unrecoverable
# error are terminal regardless of whether a completion is awaiting a claim.
# Every rejection below falls through to the normal logic rather than exiting,
# so a malformed or foreign record can never disable the gate — it can only
# fail to permit, which is the safe direction.
if [ -f "$TERMINAL_STATE_FILE" ]; then
  _ts_kind=$(jq -r 'try (if (.kind | type) == "string" then .kind else "" end) catch ""' \
    "$TERMINAL_STATE_FILE" 2>/dev/null || printf '')
  _ts_sid=$(jq -r 'try (.session_id // "") catch ""' "$TERMINAL_STATE_FILE" 2>/dev/null || printf '')
  _ts_epoch=$(jq -r 'try (if (.recorded_at_epoch | type) == "number" then (.recorded_at_epoch | floor | tostring) else "" end) catch ""' \
    "$TERMINAL_STATE_FILE" 2>/dev/null || printf '')

  # Session identity first, because it is exact. A record from an earlier
  # session is recognisably foreign and is ignored — that is what keeps a stale
  # record from silently switching the gate off, which is the worst outcome
  # available here and strictly worse than a refused stop.
  _ts_current=$(printf '%s' "$INPUT" | jq -r 'try (.session_id // "") catch ""' 2>/dev/null || printf '')
  [ -n "$_ts_current" ] || _ts_current="${CLAUDE_SESSION_ID:-}"
  # `unknown` is a SENTINEL, not an identity. An earlier revision let the
  # exact-match branch fire when both sides carried it, which skipped the window
  # entirely and honoured a six-year-old record — the gate silently off, the one
  # outcome this design ranks worst. The sentinel now always routes through the
  # window, whichever side it appears on, and a real session id never matches it.
  _ts_ok=no
  if [ -n "$_ts_sid" ] && [ "$_ts_sid" != "unknown" ] \
    && [ -n "$_ts_current" ] && [ "$_ts_current" != "unknown" ] \
    && [ "$_ts_sid" = "$_ts_current" ] && [ -n "$_ts_epoch" ]; then
    _ts_ok=yes
  elif [ "$_ts_sid" = "unknown" ] && { [ -z "$_ts_current" ] || [ "$_ts_current" = "unknown" ]; } \
    && [ -n "$_ts_epoch" ]; then
    # Neither side knows its session, so identity cannot decide it. Fall back to
    # a short window — heuristic only where it has to be. The writer stores the
    # literal `unknown` rather than a generated uuid for exactly this reason: a
    # uuid would be foreign to every session, making state 3 permanently
    # unreachable in that runtime with nothing to show why.
    _ts_now=$(date -u +%s 2>/dev/null || printf '0')
    case "$_ts_now$_ts_epoch" in
      *[!0-9]*) ;;
      *) [ "$((_ts_now - _ts_epoch))" -le 900 ] && [ "$((_ts_now - _ts_epoch))" -ge 0 ] && _ts_ok=yes ;;
    esac
  fi

  if [ "$_ts_ok" = "yes" ]; then
    case "$_ts_kind" in
      halt)
        # The record states THAT a halt occurred and WHEN — it carries no quote
        # of the user's message, by contract. A user's words can contain a
        # pasted credential, customer data, or a private path, and this file
        # persists on disk past the turn, so the transcript keeps the words and
        # the record keeps only the fact and the timestamp that locate them.
        # kind, session and epoch have already been validated above, so there
        # is nothing further to check.
        permit_state "3 (the user halted the loop)"
        ;;
      error)
        # Bounded, machine-produced evidence only: a non-zero exit code and a
        # step name from the workflow's own vocabulary. NO command string and
        # NO stderr capture — a Stride command routinely carries a bearer token
        # and stderr carries whatever the failing tool printed, and neither
        # belongs in a file that outlives the turn.
        #
        # A recoverable hook failure is not this state: honouring one would
        # permit any stop after any failed hook, a fifth state wearing state
        # 4's clothes. exit_code must be a WHOLE number in range — `type ==
        # "number"` alone accepted 0.5 and 1e300, which the PowerShell half
        # rejects, so the same record ended a session on one host and not the
        # other.
        if jq -e 'try ((.exit_code | type) == "number"
                       and (.exit_code == (.exit_code | floor))
                       and (.exit_code > -2147483648) and (.exit_code < 2147483648)
                       and (.exit_code != 0)
                       and (.step | type) == "string"
                       and (.step | test("^[a-z_]{1,32}$"))) catch false' \
          "$TERMINAL_STATE_FILE" > /dev/null 2>&1; then
          permit_state "4 (an unrecoverable error was recorded)"
        fi
        ;;
    esac
  fi
fi

# --- Terminal state 5: continuous mode is waiting for work (W3002) ---
# In continuous mode the orchestrator writes .stride/.continuous-waiting just
# before it starts stride-wait.sh in the background, and the turn then ends
# while the script polls. Without this branch the stop would meet the
# claimable-task block below and the gate would nag the agent to claim while
# the loop is legitimately waiting. Same rules as states 3 and 4: every
# rejection FALLS THROUGH to today's logic, the gate never deletes either file
# (they may belong to another session), and it never echoes their content.
#
# The record must belong to THIS session, through the session-scoped mode file
# hooks/stride-continuous.sh keeps:
#   - .stride/.continuous-mode is present and its session_id is this session's
#     (the Stop payload's, else CLAUDE_SESSION_ID). A missing, malformed or
#     foreign mode file means continuous mode is off here: the waiting record is
#     ignored, including the one left behind after the user deleted the mode file.
#   - the waiting record's session_id equals the mode file's.
#   - `unknown` is a sentinel, never an identity: when the mode file carries it,
#     the waiting record must also be at most 900 seconds old, so a crashed
#     session's leftover cannot switch the gate off. That window applies
#     whatever the payload carries, as terminal-states.md states for state 3:
#     in Claude Code the payload has a real id while CLAUDE_SESSION_ID is often
#     unset, so the writers record `unknown`, and an identity match would make
#     state 5 unreachable there. The cost is the one stride-continuous.sh
#     already accepts — two `unknown` sessions in one project are
#     indistinguishable — bounded here by the window.
# Identifier-shaped values are tested with \A...\z, not ^...$: jq's $ also
# matches before a trailing newline, which the PowerShell twin's \z refuses.
# A claim this session still holds wins: a waiting record never permits a stop
# while the loop-state file is absent and the env cache says a task is
# in_progress. That case falls through to the held-claim rule unchanged.
# A waiting record that is ours but does not parse or validate is reported as
# an unsanctioned stop — never a crash and never a block — unless a claim is
# held, when the held-claim rule decides.
CONTINUOUS_MODE_FILE="$STRIDE_DIR/.continuous-mode"
CONTINUOUS_WAITING_FILE="$STRIDE_DIR/.continuous-waiting"
if [ -f "$CONTINUOUS_WAITING_FILE" ] && [ -f "$CONTINUOUS_MODE_FILE" ]; then
  _cw_current=$(printf '%s' "$INPUT" | jq -r 'try (if (.session_id | type) == "string" then .session_id else "" end) catch ""' 2>/dev/null || printf '')
  [ -n "$_cw_current" ] || _cw_current="${CLAUDE_SESSION_ID:-}"
  _cw_mode_sid=$(jq -r 'try (if type == "object" and (.session_id | type) == "string"
                               and (.session_id | test("\\A[A-Za-z0-9_-]+\\z")) then .session_id else "" end) catch ""' \
    "$CONTINUOUS_MODE_FILE" 2>/dev/null || printf '')
  _cw_mode_ours=no
  if [ "$_cw_mode_sid" = "unknown" ]; then
    _cw_mode_ours=yes
  elif [ -n "$_cw_mode_sid" ] && [ "$_cw_mode_sid" = "$_cw_current" ]; then
    _cw_mode_ours=yes
  fi

  if [ "$_cw_mode_ours" = "yes" ]; then
    _cw_held=no
    if [ ! -f "$LOOP_STATE_FILE" ] && grep -qE "^TASK_STATUS='in_progress'$" "$ENV_CACHE_FILE" 2>/dev/null; then
      _cw_held=yes
    fi
    # One jq program validates the whole shape and prints the record's session
    # id and epoch, or nothing at all. identifier is required for `review` and
    # optional (absent or null) for `ready`; it is validated, never printed.
    _cw_fields=$(jq -r 'try (
        if type == "object"
           and (.session_id | type) == "string" and (.session_id | test("\\A[A-Za-z0-9_-]+\\z"))
           and (.mode == "ready" or .mode == "review")
           and ((.recorded_at_epoch | type) == "number")
           and (.recorded_at_epoch == (.recorded_at_epoch | floor))
           and (.recorded_at_epoch >= 0) and (.recorded_at_epoch < 100000000000)
           and (if .mode == "review"
                then ((.identifier | type) == "string" and (.identifier | test("\\A[A-Za-z0-9_-]{1,64}\\z")))
                else (.identifier == null
                      or ((.identifier | type) == "string" and (.identifier | test("\\A[A-Za-z0-9_-]{1,64}\\z"))))
                end)
        then "\(.session_id) \(.recorded_at_epoch | floor | tostring)"
        else "" end) catch ""' "$CONTINUOUS_WAITING_FILE" 2>/dev/null || printf '')
    if [ -z "$_cw_fields" ]; then
      [ "$_cw_held" = "yes" ] \
        || permit_undetermined "the continuous-waiting record could not be parsed"
    else
      _cw_sid=${_cw_fields% *}
      _cw_epoch=${_cw_fields#* }
      _cw_ok=no
      if [ "$_cw_sid" = "$_cw_mode_sid" ]; then
        if [ "$_cw_mode_sid" = "unknown" ]; then
          _cw_now=$(date -u +%s 2>/dev/null || printf '0')
          case "$_cw_now$_cw_epoch" in
            *[!0-9]*) ;;
            *) [ "$((_cw_now - _cw_epoch))" -le 900 ] && [ "$((_cw_now - _cw_epoch))" -ge 0 ] && _cw_ok=yes ;;
          esac
        else
          _cw_ok=yes
        fi
      fi
      if [ "$_cw_ok" = "yes" ] && [ "$_cw_held" = "no" ]; then
        permit_state "5 (continuous mode is waiting for work)"
      fi
    fi
  fi
fi

# --- No loop state: nothing to gate on, OR a claim is still held (W2178) ---
#
# The loop-state file is written by a completion and cleared by ANY claim, so
# its presence names the LAST lifecycle event. Present -> a completion, and the
# W2124 condition below applies unchanged. Absent -> a claim with no completion
# after it, which is the second block condition. The two are the sides of one
# file test, so they are mutually exclusive and the gate still makes AT MOST
# ONE bounded API call on every path.
if [ ! -f "$LOOP_STATE_FILE" ]; then
  # LOCAL PRE-FILTER, and a filter rather than the evidence. Both keys are
  # refreshed only at claim time or from a hook's own server-supplied env, and
  # a claim whose response did not parse KEEPS the previous task's values -- so
  # a passing pre-filter proves nothing, and a failing one costs only a missed
  # gate, which is the safe side. What it buys is the thing an exit-path hook
  # cannot afford to lose: on the overwhelming majority of stops it is one grep
  # and no network, exactly as before this condition existed.
  #
  # The pattern IS the shape check. The writer single-quote escapes values, so
  # an identifier renders as TASK_IDENTIFIER='W123'; the anchored charset is
  # the one the identifier tests below already enforce, so a non-conforming
  # value is never extracted rather than extracted and then rejected.
  HELD_IDENT=$(grep -m1 -E "^TASK_IDENTIFIER='[A-Za-z0-9_.:-]{1,64}'$" \
    "$ENV_CACHE_FILE" 2>/dev/null | sed -e "s/^TASK_IDENTIFIER='//" -e "s/'$//" || printf '')
  # A dot segment passes the charset and would be normalised away by curl,
  # aiming the request at a different path. Refused by name.
  case "$HELD_IDENT" in '.'|'..') HELD_IDENT='' ;; esac
  if [ -z "$HELD_IDENT" ] \
    || ! grep -qE "^TASK_STATUS='in_progress'$" "$ENV_CACHE_FILE" 2>/dev/null; then
    # The pre-existing path, unchanged and still silent: this fires on every
    # Stop in every project that is not mid-claim, and a line here would be
    # gate chatter on every stop in the repository.
    reset_block_counter
    exit 0
  fi

  # (W2255) A stride subagent is still running while this claim is held:
  # permit_if_subagent_running, above, says why and how it is bounded.
  permit_if_subagent_running "$HELD_IDENT" "still holds a claim"

  # --- The bounded call, bounded the same three ways as the one below ---
  command -v curl > /dev/null 2>&1 || permit_undetermined "curl is not available"
  _held_base=$(resolve_stride_api_url)
  _held_token=$(resolve_stride_api_token)
  if [ -z "$_held_base" ] || [ -z "$_held_token" ]; then
    permit_undetermined "no API URL or token could be resolved"
  fi
  # A field projection, not the full document. curl's own stderr is discarded
  # so it can never reach this hook's stderr, and the token reaches only the
  # header, on stdin.
  _held_resp=$(printf 'Authorization: Bearer %s\n' "$_held_token" | curl -q -s --globoff $(stride_no_proxy "$_held_base") \
    --proto '=http,https' --connect-timeout 3 --max-time 5 -w '\n%{http_code}' -H @- \
    "$_held_base/api/tasks/$HELD_IDENT?fields=status,claim_expires_at,completed_by_id" \
    2>/dev/null || printf '')
  [ -n "$_held_resp" ] \
    || permit_undetermined "the API could not be reached, or the request timed out"
  _held_code="${_held_resp##*$'\n'}"
  _held_body="${_held_resp%$'\n'*}"
  # The status is recovered by splitting on the last newline, which only yields
  # curl's -w value when curl exited 0 and appended it. On a truncated response
  # (--max-time 5 against a slow or large body exits 28) the partial,
  # SERVER-WRITTEN body is still in $_held_resp and this split hands back its
  # tail instead. Unshaped, that lands verbatim on stderr in the message below.
  # Shape it first: three digits or nothing. This mirrors the PowerShell half,
  # which casts to [int] and so was never exposed.
  case "$_held_code" in
    [0-9][0-9][0-9]) ;;
    *) permit_undetermined "the API response was truncated" ;;
  esac
  if [ "$_held_code" != "200" ]; then
    # A 404 here is NOT state 1. State 1 is a statement about the Ready queue,
    # which this call never asks about. It means the pointer names nothing this
    # token can see, so no claim is held and the record is dead.
    if [ "$_held_code" = "404" ]; then
      reset_block_counter
      permit_undetermined "the claimed task could not be found"
    fi
    if [ "$_held_code" = "000" ]; then
      permit_undetermined "the API could not be reached, or the request timed out"
    fi
    permit_undetermined "the API answered $_held_code"
  fi
  printf '%s' "$_held_body" | jq -e 'type == "object"' > /dev/null 2>&1 \
    || permit_undetermined "the claimed task response could not be parsed"
  # The projection always carries id and identifier, so the answer can be
  # checked against the question. A gate that cannot say which task it is
  # refusing over must not refuse.
  printf '%s' "$_held_body" \
    | jq -e --arg id "$HELD_IDENT" 'try (.data.identifier == $id) catch false' > /dev/null 2>&1 \
    || permit_undetermined "the API answered for a different task"

  # THREE conditions, each separately load-bearing. Verified against the server
  # in this repository rather than assumed:
  #   status -- necessary but NOT sufficient. completion_changeset sets
  #     completed_by_id and moves the task to Review but NEVER touches :status,
  #     so a task completed with needs_review true sits in Review still reading
  #     in_progress. Blocking on status alone would refuse sanctioned terminal
  #     state 2, which the pitfalls rank as the worst outcome here.
  #   completed_by_id -- the discriminator that separates a held claim from a
  #     completion awaiting review. Set on BOTH completion paths.
  #   claim_expires_at -- the server's own claimable set is
  #     `status == :open or (status == :in_progress and claim_expires_at < now)`,
  #     so an expired claim is already released to whoever asks next and is not
  #     held. It also gives the whole condition a hard staleness ceiling: no
  #     env cache older than the claim window can produce a block.
  if ! printf '%s' "$_held_body" \
    | jq -e 'try (.data.status == "in_progress") catch false' > /dev/null 2>&1; then
    reset_block_counter
    permit_undetermined "the claimed task is no longer in progress"
  fi
  if ! printf '%s' "$_held_body" \
    | jq -e 'try ((.data | has("completed_by_id") | not) or .data.completed_by_id == null) catch false' \
      > /dev/null 2>&1; then
    reset_block_counter
    permit_undetermined "the claimed task has already been completed"
  fi
  # Fixed-width ISO-8601 UTC on both sides, compared as TEXT. No date
  # arithmetic and no `date -d`, which is GNU-only and would make this branch
  # behave differently on macOS than on Linux. The server renders
  # :utc_datetime at second precision, so the value is exactly 20 characters
  # and lexical order IS chronological order. Anything not of that shape
  # permits.
  _held_exp=$(printf '%s' "$_held_body" \
    | jq -r 'try (if (.data.claim_expires_at | type) == "string" then .data.claim_expires_at else "" end) catch ""' \
      2>/dev/null || printf '')
  case "$_held_exp" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;;
    *) reset_block_counter
       permit_undetermined "the claimed task records no usable claim expiry" ;;
  esac
  _held_now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')
  [ -n "$_held_now" ] || permit_undetermined "the current time could not be read"
  if ! [ "$_held_exp" \> "$_held_now" ]; then
    reset_block_counter
    permit_undetermined "the claim on the task has expired"
  fi

  # --- The SAME re-block budget, namespaced by fact rather than by file ---
  # The key is held:<IDENT>, not the bare identifier. The two branches state
  # two different facts about the same task, and with a bare key a session that
  # burned its budget refusing a held claim on W1 would then find the budget
  # already spent when it completed W1 and skip a real gate. One counter, one
  # file, two keys.
  _held_key="held:$HELD_IDENT"
  _held_count=$(read_block_count "$_held_key")
  if [ "$((_held_count + 1))" -gt "$STOP_GATE_MAX_BLOCKS" ]; then
    printf 'stride-stop-gate: already refused this stop %s time(s) for %s\n' \
      "$_held_count" "$HELD_IDENT" >&2
    permit_undetermined "the re-block budget for this held claim is spent"
  fi
  # WRITE FIRST, AND PERMIT IF THE WRITE FAILS -- the same rule and the same
  # reason as the completion branch: a block this gate cannot count is a block
  # it cannot bound, and an unbounded block wedges the session.
  mkdir -p "$STRIDE_DIR" 2>/dev/null \
    || permit_undetermined "the .stride directory could not be created"
  if ! printf '%s %s\n' "$_held_key" "$((_held_count + 1))" | stride_state_write "$BLOCK_COUNTER_FILE"; then
    permit_undetermined "the block count could not be recorded, and an uncounted block cannot be bounded"
  fi

  # The identifier named is the HELD task -- the one the agent must act on.
  # Note the deliberate inversion from the completion branch, which names the
  # CLAIMABLE task and never the completed one.
  emit_block "Stride: this session cannot end yet. Task ${HELD_IDENT} is still claimed by this session and was never completed. Complete it with the stride:stride-workflow skill, or release it with POST /api/tasks/${HELD_IDENT}/unclaim — either clears this gate. To stop anyway, stop again — this gate refuses at most ${STOP_GATE_MAX_BLOCKS} time(s) for one held claim — or set STRIDE_ALLOW_STOP=1."
fi

# --- AC6: the last completion needs human review, so the loop legitimately stops ---
# Only the literal JSON boolean false proceeds. true, "false" as a string,
# null, an absent key, and an unparseable file all land here, which makes this
# one rule cover AC6 and every malformed-file case at once.
# A file that does not parse records no completion and no review requirement,
# so it cannot establish state 2. Announcing one would file an unsanctioned
# stop under a sanctioned state — exactly the audit failure this design exists
# to remove — so it is reported as undetermined instead.
if ! jq -e . "$LOOP_STATE_FILE" > /dev/null 2>&1; then
  reset_block_counter
  permit_undetermined "the loop-state file could not be parsed"
fi
if ! jq -e 'try ((.needs_review | type) == "boolean") catch false' "$LOOP_STATE_FILE" > /dev/null 2>&1; then
  reset_block_counter
  permit_undetermined "the loop-state file records no usable needs_review"
fi
if jq -e 'try (.needs_review == true) catch false' "$LOOP_STATE_FILE" > /dev/null 2>&1; then
  reset_block_counter
  # Reached before the network leg, deliberately: state 2 is decided by the
  # completion record alone and needs no API call to establish.
  permit_state "2 (the completed task needs human review)"
fi

COMPLETED_IDENT=$(jq -r 'try (.identifier // "") catch ""' "$LOOP_STATE_FILE" 2>/dev/null || printf '')
# Same charset rule the writer enforces (stride-hook.sh loop_state_safe). Used
# only as the counter's key, but validated anyway: it is read off disk and a
# value that is not identifier-shaped means the file is not what it claims.
case "$COMPLETED_IDENT" in
  '') permit_undetermined "the loop-state file records no identifier" ;;
  *[!A-Za-z0-9_.:-]*) permit_undetermined "the completed identifier is not identifier-shaped" ;;
esac
[ "${#COMPLETED_IDENT}" -le 64 ] \
  || permit_undetermined "the completed identifier is longer than 64 characters"

# (W3324) A stride subagent still running after a completion -- a dispatcher's
# stride:task-runner above all -- is the agent waiting for its own work, not an
# agent walking away from the queue. The same check, window and record as the
# held-claim branch; it comes after state 2, which needs no exemption, and
# before the network leg, so a deferred stop makes no API call and spends none
# of the re-block budget.
permit_if_subagent_running "$COMPLETED_IDENT" "completed with no claim after it"

# --- The network leg, reached only when the local evidence already says block ---
command -v curl > /dev/null 2>&1 || permit_undetermined "curl is not available"

_api_base=$(resolve_stride_api_url)
_token=$(resolve_stride_api_token)
if [ -z "$_api_base" ] || [ -z "$_token" ]; then
  permit_undetermined "no API URL or token could be resolved"
fi

# --- AC7: bounded, and bounded twice ---
# --max-time 5 rather than the 10 used elsewhere in this plugin: this hook sits
# in the user's exit path, and an API that cannot answer in five seconds is one
# whose answer is not worth making someone wait for. --connect-timeout 3 fails
# fast against a black-holed host. The hooks.json timeout is an independent
# third bound, and a harness kill exits non-2, which permits.
# curl's own stderr is discarded so it can never reach this hook's stderr.
next_get() {
  printf 'Authorization: Bearer %s\n' "$_token" | curl -q -s --globoff $(stride_no_proxy "$_api_base") \
    --proto '=http,https' --connect-timeout 3 --max-time 5 -w '\n%{http_code}' -H @- \
    "$_api_base$1" 2>/dev/null || printf ''
}

# (W3324) The session's skip list rides on the request as exclude=, exactly as
# the ready wait sends it: only when the file exists, only the helper's own
# validated output, and only identifiers and commas, or nothing. No skip file
# means the request, and every answer below, is the one this gate always made.
_excl=''
if [ -f "$SKIP_FILE" ]; then
  _excl=$(CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$SKIP_HELPER" exclude 2>/dev/null || printf '')
  case "$_excl" in *[!A-Za-z0-9,]*) _excl='' ;; esac
fi
_next_path="/api/tasks/next?response_view=slim"
[ -z "$_excl" ] || _next_path="$_next_path&exclude=$_excl"
_resp=$(next_get "$_next_path")
# A server that refuses exclude= (422) is asked once more without it; the
# whole-list check below still keeps a skipped task from being named. This is
# the one path with a second call. A 422 is a fast answer, and should the pair
# outrun the hooks.json timeout, the harness kill exits non-2, which permits.
if [ -n "$_excl" ] && [ "${_resp##*$'\n'}" = "422" ]; then
  _resp=$(next_get "/api/tasks/next?response_view=slim")
fi

# --- AC4: transport failure, DNS failure, or timeout ---
[ -n "$_resp" ] || permit_undetermined "the API could not be reached, or the request timed out"

_code="${_resp##*$'\n'}"
_body="${_resp%$'\n'*}"
# Shaped for the same reason as the held-claim call above: on a truncated
# response this split yields the server-written body's tail rather than curl's
# status, and it reaches stderr below.
case "$_code" in
  [0-9][0-9][0-9]) ;;
  *) permit_undetermined "the API response was truncated" ;;
esac

# --- AC4 and AC5: any non-200. An empty Ready queue answers 404 with an
# {"error": ...} body, so both criteria are discharged by this one test. The
# body on that path is server-controlled text and is never parsed or echoed.
# An empty Ready column answers 404 — verified against the live API — so a 404
# IS state 1, not merely a failure to determine one. Every other non-200 is a
# server we could not get an answer from, which establishes nothing.
if [ "$_code" != "200" ]; then
  if [ "$_code" = "404" ]; then
    permit_state "1 (no claimable task remains)"
  fi
  if [ "$_code" = "000" ]; then
    permit_undetermined "the API could not be reached, or the request timed out"
  fi
  permit_undetermined "the API answered $_code"
fi

printf '%s' "$_body" | jq -e . > /dev/null 2>&1 \
  || permit_undetermined "the API response could not be parsed"
printf '%s' "$_body" | jq -e 'type == "object"' > /dev/null 2>&1 \
  || permit_undetermined "the API response was not an object"

# --- AC5, the 200-shaped case: a body with no usable task ---
NEXT_IDENT=$(printf '%s' "$_body" \
  | jq -r 'try (if (.data.identifier | type) == "string" then .data.identifier else "" end) catch ""' \
    2>/dev/null || printf '')
# A 200 carrying no usable identifier is the other shape of state 1.
[ -n "$NEXT_IDENT" ] || permit_state "1 (no claimable task remains)"

# This is the only server-controlled string that reaches the block message, so
# it is refused rather than sanitised if it is not identifier-shaped — a second
# line of defence for AC8 as much as a correctness check.
case "$NEXT_IDENT" in
  *[!A-Za-z0-9_.:-]*)
    permit_undetermined "the next task identifier is not identifier-shaped" ;;
esac
# Length folded in beside the charset test so the halves agree: the PowerShell
# twin checks both inside Test-IdentifierShaped, and a bare exit here made the
# same input silent on one half and reported on the other.
[ "${#NEXT_IDENT}" -le 64 ] \
  || permit_undetermined "the next task identifier is longer than 64 characters"

# (W3324) Never name a skipped task claimable. An older server ignores
# exclude=, and exclude= carries only the 50 most recent entries, so the answer
# is checked against the whole live list, as the ready wait checks it. A hit
# means nothing claimable remains outside this session's skip list. Before the
# re-block guard, so it spends none of the budget.
if [ -f "$SKIP_FILE" ]; then
  _next_up=$(printf '%s' "$NEXT_IDENT" | tr '[:lower:]' '[:upper:]')
  while read -r _sk _rest; do
    [ "$_sk" = "$_next_up" ] \
      && permit_state "1 (no claimable task remains outside this session's skip list)"
  done <<SKIPPED
$(CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$SKIP_HELPER" list 2>/dev/null)
SKIPPED
fi

# --- The re-block guard ---
_count=$(read_block_count "$COMPLETED_IDENT")
if [ "$((_count + 1))" -gt "$STOP_GATE_MAX_BLOCKS" ]; then
  # PERMIT, and deliberately do NOT delete the counter. Deleting it here is
  # what made the budget per-counter-lifetime instead of per-completion: the
  # next stop started from zero and the cycle ran 2,2,0,2,2,0 forever, so every
  # later session paid two more blocks for the same stale completion. Leaving
  # the spent record in place makes "at most N refusals for ONE unfollowed
  # completion" true as written. It is still cleared at the two points that
  # genuinely end this completion's life — the loop-state file disappearing, or
  # its identifier changing — both handled above.
  printf 'stride-stop-gate: already refused this stop %s time(s) for %s\n' \
    "$_count" "$COMPLETED_IDENT" >&2
  permit_undetermined "the re-block budget for this completion is spent"
fi

# WRITE FIRST, AND PERMIT IF THE WRITE FAILS. The order is load-bearing: a
# block this gate cannot count is a block it cannot bound, and an unbounded
# block wedges the session. This guard exists precisely because wedging is
# worse than missing a gate, so its own failure has to resolve on the
# missing-a-gate side.
mkdir -p "$STRIDE_DIR" 2>/dev/null \
  || permit_undetermined "the .stride directory could not be created"
if ! printf '%s %s\n' "$COMPLETED_IDENT" "$((_count + 1))" | stride_state_write "$BLOCK_COUNTER_FILE"; then
  permit_undetermined "the block count could not be recorded, and an uncounted block cannot be bounded"
fi

# --- AC1 + AC2 ---
# The identifier named is the CLAIMABLE task from /api/tasks/next, never the
# loop-state file's identifier, which names the task just COMPLETED. Naming
# that one would tell the agent to claim work it has already finished.
emit_block "Stride: this session cannot end yet. The last completed task recorded no review requirement, and Stride's Ready column still has a claimable task: ${NEXT_IDENT}. Claim it with the stride:stride-workflow skill, which clears this gate. To stop anyway, stop again — this gate refuses at most ${STOP_GATE_MAX_BLOCKS} time(s) for one unfollowed completion — or set STRIDE_ALLOW_STOP=1."
