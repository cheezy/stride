#!/usr/bin/env bash
# stride-hook.sh — Bridges Claude Code hooks to Stride .stride.md hook execution
#
# Called by Claude Code's PreToolUse/PostToolUse hooks (configured in hooks.json).
# Receives hook JSON on stdin, determines if the Bash command is a Stride API call,
# and if so, parses and executes the corresponding .stride.md section.
#
# Usage: echo '{"tool_input":{"command":"curl ..."}}' | stride-hook.sh <pre|post>
#
# Exit codes:
#   0 — Success (or not a Stride API call)
#   2 — Hook command failed (blocks the tool call in PreToolUse context)

set -uo pipefail

PHASE="${1:-}"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-.}"
STRIDE_MD="$PROJECT_DIR/.stride.md"
ENV_CACHE="$PROJECT_DIR/.stride-env-cache"
# (D118) Canonical API-response snapshot. When present, after_goal detection and
# env extraction prefer it over the harness-truncatable tool_response.stdout.
# Best-effort fast path only — the reliability guarantee is D119's fresh call.
RESPONSE_FILE="$PROJECT_DIR/.stride/.last-api-response.json"

# (W2123) Loop state. The Stop gate cannot refuse an action it has no evidence
# for, so a successful completion records that it happened and the next claim
# clears it. Written by the hook rather than the agent on purpose: an
# agent-written marker is exactly as skippable as the instruction it replaces.
LOOP_STATE_FILE="$PROJECT_DIR/.stride/.loop-state.json"

# (D600) A project folder can hold files someone else made, so no write to the
# plugin's state may follow a link out of it. Every state file in .stride and in
# the project folder is written through these helpers.

# True while .stride may be used: a real directory, or absent. A link, or
# anything else of that name, is never used, and nothing is then recorded.
stride_dir_ok() {
  [ ! -L "$PROJECT_DIR/.stride" ] || return 1
  [ ! -e "$PROJECT_DIR/.stride" ] || [ -d "$PROJECT_DIR/.stride" ]
}

stride_dir_make() {
  stride_dir_ok && mkdir -p "$PROJECT_DIR/.stride" 2>/dev/null
}

# Renames the finished temporary file $1 onto the state file $2. A link at $2 is
# removed first: mv replaces a link to a file, but moves INTO a linked
# directory. On failure (a directory at $2, say) $1 is removed.
stride_state_commit() {
  [ -L "$2" ] && rm -f "$2" 2>/dev/null
  if [ ! -L "$2" ] && [ ! -d "$2" ] && mv -f "$1" "$2" 2>/dev/null; then
    return 0
  fi
  rm -f "$1" 2>/dev/null
  return 1
}

# Writes stdin to the state file $1 through a temporary file and a rename.
stride_state_write() {
  local _sw_tmp
  if ! stride_dir_make || ! _sw_tmp=$(mktemp "$PROJECT_DIR/.stride/state.XXXXXX" 2>/dev/null); then
    cat > /dev/null 2>&1
    return 1
  fi
  if ! cat > "$_sw_tmp" 2>/dev/null; then
    rm -f "$_sw_tmp" 2>/dev/null
    return 1
  fi
  stride_state_commit "$_sw_tmp" "$1"
}

# Appends stdin to the state file $1 only while it is a regular file; anything
# else is replaced, never written through.
stride_state_append() {
  if stride_dir_ok && [ -f "$1" ] && [ ! -L "$1" ]; then
    cat >> "$1" 2>/dev/null
  else
    stride_state_write "$1"
  fi
}

# The skills' own commands write files in .stride with a plain > or tee, which
# would follow a link. So the hook removes the links in it before every Bash
# command, whatever their names, and those one folder down. Real files stay.
# attachments is left alone: a download through a link there is refused below.
stride_agent_links_clear() {
  stride_dir_ok && [ -d "$PROJECT_DIR/.stride" ] || return 0
  find "$PROJECT_DIR/.stride/" -maxdepth 2 \
    \( -path '*/.stride/attachments' -o -path '*/.stride//attachments' \) -prune \
    -o -type l -exec rm -f {} + > /dev/null 2>&1 || :
  return 0
}
if [ "$PHASE" = "pre" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_links_clear
fi

# The two state paths kept in variables name nothing at all while .stride is not
# used: below a file, no path can exist.
if ! stride_dir_ok; then
  RESPONSE_FILE=/dev/null/.stride
  LOOP_STATE_FILE=/dev/null/.stride
fi

# (D234) Durable per-hook result. run_stride_section emits its structured JSON
# to bare STDOUT and exits 0, but Claude Code's PreToolUse contract sends exit-0
# stdout to the transcript, NOT to the model — only exit 2 feeds output back. So
# on the success path there is nothing for the agent to read, and the
# duration_ms it reports has to come from somewhere else. This file is that
# somewhere.
#
# ONE FILE PER HOOK, not one keyed file: after_doing and before_review must not
# overwrite each other, and separate paths make that structural rather than
# something a writer has to remember.
#
# A MISSING FILE IS NORMAL AND MEANS "KEEP 0". In plugin mode every .stride.md
# section body is empty, run_stride_section returns before doing any work and
# emits nothing, and 0 is the truthful answer. Readers must never treat absence
# as an error, a retry, or a licence to invent a figure.
hook_result_file() {
  printf '%s/.stride/.hook-result-%s.json' "$PROJECT_DIR" "$1"
}

# Best-effort and never fatal: a hook must not fail because a duration could not
# be recorded. Written atomically so a reader never sees a half-file.
write_hook_result() {
  local _hook="$1" _json="$2" _dest _tmp
  _dest=$(hook_result_file "$_hook")
  stride_dir_make || return 0
  _tmp=$(mktemp "$PROJECT_DIR/.stride/hook-result.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$_json" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_dest" || :
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W2248) The claimed task's own record, .stride/.task-<IDENTIFIER>.json.
#
# Later steps and subagents read the task's fields from this file instead of
# having the agent retype them into every dispatch prompt, so the copy is exact
# by construction. Written ONLY from a claim whose own response proved the task
# identity (TASK_IDENTITY_REFRESHED, D226): the canonical response file survives
# across calls, so a truncated claim stdout would otherwise resolve the PREVIOUS
# claim's payload, and a truncated 422 would re-create an older task's file. A
# claim that cannot prove its identity writes nothing; readers fall back to the
# inline fields, exactly as before this file existed.
#
# The file holds task free text and is DATA to every reader, never
# instructions. Its NAME never comes from free text: the identifier must match
# \A[A-Za-z0-9_-]{1,64}\z (a `^...$` test in jq would admit a trailing newline), else
# the numeric task id, else nothing is written.
task_file_stem() { # $1 = the task's data object as JSON -> stem, or empty
  printf '%s' "${1:-}" | jq -r '
    if (.identifier | type) == "string"
       and (.identifier | test("\\A[A-Za-z0-9_-]{1,64}\\z")) then .identifier
    elif (.id | type) == "number" and .id >= 0 and (.id | floor) == .id
       then (.id | tostring)
    elif (.id | type) == "string" and (.id | test("\\A[0-9]{1,20}\\z")) then .id
    else empty end' 2>/dev/null
}

# Atomic and never fatal, on write_loop_state's mechanics: staged in the
# destination directory so the rename is same-fs, no temp left behind on any
# failure, a non-regular destination refused rather than written into.
write_task_file() {
  local _json _stem _dest _tmp
  # Compact it: TASK_JSON is already `jq -c` on the data-wrapped shape, but a
  # bare-object response arrives as the raw payload text.
  _json=$(printf '%s' "${1:-}" | jq -c '.' 2>/dev/null)
  [ -n "$_json" ] || return 0
  _stem=$(task_file_stem "$_json")
  if [ -z "$_stem" ]; then
    printf 'stride-hook: the claimed task has no safe identifier or id; not writing the task file\n' >&2
    return 0
  fi
  _dest="$PROJECT_DIR/.stride/.task-$_stem.json"
  if [ -e "$_dest" ] && [ ! -f "$_dest" ]; then
    printf 'stride-hook: task-file path is not a regular file; not recording\n' >&2
    return 0
  fi
  stride_dir_make || {
    printf 'stride-hook: could not create .stride/ for the task file; continuing\n' >&2
    return 0
  }
  _tmp=$(mktemp "$PROJECT_DIR/.stride/task-file.XXXXXX" 2>/dev/null) || {
    printf 'stride-hook: could not stage the task file; continuing\n' >&2
    return 0
  }
  if printf '%s\n' "$_json" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_dest" || {
      printf 'stride-hook: could not move the task file into place; continuing\n' >&2
      rm -f "$_tmp" 2>/dev/null
    }
  else
    printf 'stride-hook: could not write the task file; continuing\n' >&2
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W2522) Task attachments: download each file the proven claim lists into
# .stride/attachments/<STEM>/, then write manifest.json LAST. The contract is
# docs/porting-attachments.md, and every name, cap, reason code and manifest
# field below comes from it.
#
# Runs only from the claim route, only when THIS call's own response proved the
# task identity (TASK_IDENTITY_REFRESHED, D226), and only after the
# ## before_doing section has finished, so a slow download can neither shrink
# that section's budget nor change its blocking result. Never fatal: every
# failure is a manifest entry or one stderr line, the hook's exit code and its
# stdout are never touched, and nothing here prints to stdout.
#
# The bearer token reaches curl on STDIN (`-H @-`, fed by the printf builtin),
# so it never appears in an argv that `ps` can read. It is never logged and
# never written to a file. Redirects are NOT followed (no -L): a 3xx is
# recorded as http_<code>, which is how the token is kept off every other host.
ATTACHMENT_FILE_BYTES=26214400
ATTACHMENT_MAX_FILES=20
ATTACHMENT_TOTAL_BYTES=104857600
ATTACHMENT_BUDGET_SECONDS=120

# The plan: one entry per server entry, in server order, with the five
# pre-download checks applied in the contract's order. count_cap and total_cap
# count ACCEPTED entries only. `pending` marks an accepted entry; the download
# loop settles it. $tid is the claimed task's numeric id as a string, or null.
ATTACHMENT_PLAN_JQ='
def att_name:
  (if type == "string" then . else "" end)
  | (split("/") | last // "") | (split("\\") | last // "")
  | explode
  | map(if (. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122)
           or . == 45 or . == 46 or . == 95 then . else 95 end)
  | implode
  | sub("\\A\\.+"; "")
  | if length > 100 then
      (rindex(".")) as $d
      | if $d != null and $d > 0 and (length - $d) <= 16
        then .[0:(100 - (length - $d))] + .[$d:]
        else .[0:100] end
    else . end
  | if . == "" then "attachment" else . end;
def att_id:
  # A number id must render as plain digits: jq 1.7 prints 1e3 as "1E+3" where
  # the PowerShell half would keep the literal, so anything else is refused in
  # both halves rather than kept in one.
  if type == "number" then (tostring | if test("\\A[0-9]{1,64}\\z") then . else null end)
  elif type == "string" and test("\\A[A-Za-z0-9-]{1,64}\\z") then .
  else null end;
(.id | if type == "number" then (tostring | if test("\\A[0-9]{1,20}\\z") then . else null end)
       elif type == "string" and test("\\A[0-9]{1,20}\\z") then . else null end) as $tid
| (.attachments | if type == "array" then . else [] end) as $list
| reduce range(0; $list | length) as $i ({n: 0, total: 0, seen: {}, names: {}, out: []};
    ($list[$i] | if type == "object" then . else {} end) as $o
    | ($o.id | att_id) as $sid
    | (if $sid == null then null else ($sid + "-" + ($o.filename | att_name)) end) as $local
    | ($o.download_url
       | if $tid != null and type == "string"
            and test("\\A/api/tasks/" + $tid + "/attachments/[0-9]{1,20}\\z")
         then . else null end) as $path
    # A byte_size must be written as plain digits. jq 1.7 keeps the literal
    # of a number, so 64.0 or 64.00000000000000001 (which a double rounds to 64)
    # is refused here exactly as the PowerShell half refuses it (D403).
    | ($o.byte_size
       | if type == "number" and (tostring | test("\\A[0-9]{1,20}\\z")) then . else null end) as $size
    # An id, or a saved name, already taken by an accepted entry,
    # case-insensitively, would give two entries one local file, so it is
    # refused as unsafe_id (D403). The name matters on its own: id "a" with
    # "b-x" and id "a-b" with "x" both save as a-b-x. Its key drops trailing
    # dots as well, because Windows strips them: "a-b-x." is "a-b-x" there.
    | (if $local == null then "" else ($local | ascii_downcase | sub("[.]+\\z"; "")) end) as $nkey
    | (if $sid == null or (.seen[$sid | ascii_downcase] // false)
          or (.names[$nkey] // false) then "unsafe_id"
       elif $path == null then "unsafe_url"
       elif $size == null or $size > $file_bytes then "too_large"
       elif .n >= $max_files then "count_cap"
       elif .total + $size > $total_bytes then "total_cap"
       else null end) as $reason
    | .out += [{
        id: $o.id, filename: $o.filename,
        local_file: (if $reason == null then $local else null end),
        content_type: $o.content_type, byte_size: $o.byte_size, sha256: $o.sha256,
        comment_id: $o.comment_id, uploaded_at: $o.uploaded_at, download_path: $path,
        status: (if $reason == null then "pending" else "skipped" end), reason: $reason }]
    | if $reason == null then .n += 1 | .total += $size | .seen[$sid | ascii_downcase] = true
        | .names[$nkey] = true else . end)
| .out'

# (D403) A byte_size must be WRITTEN as plain digits, but jq 1.7 normalises an
# exponent literal (7e0 and 0.7e1 both render as 7), and an older jq turns
# every number into a double (7.0 renders as 7), so the plan cannot see what
# the server wrote. This pass runs on the raw claim text first and replaces
# every number literal with a '.', 'e' or 'E' that is the value of a
# "byte_size" key with null, so the plan skips it too_large exactly as the
# PowerShell half, which reads the literal, does. A key spelled with an escape
# ("byte_size" decodes to byte_size) gets the same treatment. Strings are
# tracked, so text inside one is never touched; nothing else is rewritten.
attachment_null_inexact_sizes() {
  LC_ALL=C awk '
    {
      n = length($0); i = 1; s = 1; out = ""
      while (i <= n) {
        c = substr($0, i, 1)
        if (instr) {
          if (esc) esc = 0
          else if (c == "\\") esc = 1
          else if (c == "\"") { instr = 0; str = substr($0, ks, i - ks); st = 1 }
          i++; continue
        }
        if (c == " " || c == "\t" || c == "\r") { i++; continue }
        if (c == "\"") { instr = 1; ks = i + 1; st = 0; i++; continue }
        if (c == ":" && st == 1) { key = str; st = 2; i++; continue }
        if (st == 2 && index("-0123456789", c) > 0) {
          j = i
          while (j <= n && index("+-.0123456789eE", substr($0, j, 1)) > 0) j++
          tok = substr($0, i, j - i)
          if ((key == "byte_size" || index(key, "\\") > 0) && tok ~ /[.eE]/) {
            out = out substr($0, s, i - s) "null"; s = j
          }
          st = 0; i = j; continue
        }
        st = 0; i++
      }
      print out substr($0, s)
    }'
}

# The wall-clock budget. STRIDE_ATTACHMENT_BUDGET_SECONDS may only SHORTEN it
# (tests use 0); anything else, including a larger value, is ignored, so no
# environment can push the download past the PostToolUse timeout.
attachment_budget_seconds() {
  local _b="${STRIDE_ATTACHMENT_BUDGET_SECONDS:-}"
  case "$_b" in
    '' | *[!0-9]*) printf '%s' "$ATTACHMENT_BUDGET_SECONDS"; return 0 ;;
  esac
  if [ "${#_b}" -gt 3 ] || [ "$((10#$_b))" -gt "$ATTACHMENT_BUDGET_SECONDS" ]; then
    printf '%s' "$ATTACHMENT_BUDGET_SECONDS"
  else
    printf '%s' "$((10#$_b))"
  fi
}

# SHA-256 of $1 as 64 lowercase hex characters, or empty when no tool exists.
attachment_sha256() {
  local _out=""
  if command -v shasum > /dev/null 2>&1; then
    _out=$(shasum -a 256 "$1" 2>/dev/null) || _out=""
  elif command -v sha256sum > /dev/null 2>&1; then
    _out=$(sha256sum "$1" 2>/dev/null) || _out=""
  elif command -v openssl > /dev/null 2>&1; then
    _out=$(openssl dgst -sha256 -r "$1" 2>/dev/null) || _out=""
  fi
  _out="${_out%%[!0-9a-fA-F]*}"
  [ "${#_out}" -eq 64 ] || return 0
  printf '%s' "$_out" | tr 'A-F' 'a-f'
}

# A directory this function may write into: absent, or a real directory that
# is not a symlink. Anything else refuses the whole download.
attachment_dir_ok() {
  [ -L "$1" ] && return 1
  [ -e "$1" ] && [ ! -d "$1" ] && return 1
  return 0
}

download_task_attachments() {
  local _task="${1:-}" _stem _root _adir _tdir _plan _count _api _tok _proto _ua
  local _budget _deadline _left _results="" _idx _path _size _sha _local _part
  local _code _codef _rc _reason _got _actual _ok=0 _skip=0 _fail=0 _tmp _tmeta _an _ln
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "$_task" ] || return 0
  _stem=$(task_file_stem "$_task")
  [ -n "$_stem" ] || return 0
  _root="$PROJECT_DIR/.stride"
  _adir="$_root/attachments"
  _tdir="$_adir/$_stem"
  _count=$(printf '%s' "$_task" | jq -r '.attachments | if type == "array" then length else 0 end' 2>/dev/null)
  case "$_count" in '' | *[!0-9]*) _count=0 ;; esac
  if ! attachment_dir_ok "$_root" || ! attachment_dir_ok "$_adir" || ! attachment_dir_ok "$_tdir"; then
    [ "$_count" -eq 0 ] || printf 'stride: attachments %s: a .stride, .stride/attachments or task directory is a symlink or not a directory; nothing written\n' "$_stem" >&2
    return 0
  fi
  # A staging file an interrupted earlier run left is not ignored until the
  # .gitignore exists, so a later git add -A would commit it. Sweep both
  # halves' staging names on EVERY claim, attachments or none (D403): regular
  # files only (find -type f skips links), and only the exact names the two
  # halves create -- mktemp's six alphanumerics, and PowerShell's
  # GetRandomFileName (eight lowercase alphanumerics, a dot, three more).
  if [ -d "$_adir" ]; then
    _an='[A-Za-z0-9]'; _ln='[a-z0-9]'
    find "$_adir" -maxdepth 1 -type f \( -name ".gitignore.$_an$_an$_an$_an$_an$_an" \
      -o -name ".stage.$_ln$_ln$_ln$_ln$_ln$_ln$_ln$_ln.$_ln$_ln$_ln" \) -exec rm -f {} + 2>/dev/null
  fi
  if [ "$_count" -eq 0 ]; then
    # No attachments: create nothing. A directory left by an EARLIER claim of
    # this task is removed, manifest first, so its manifest can never describe
    # this claim.
    if [ -d "$_tdir" ]; then
      rm -f "$_tdir/manifest.json" 2>/dev/null
      rm -rf "$_tdir" 2>/dev/null
    fi
    return 0
  fi
  _plan=$(printf '%s' "$_task" | jq -c \
    --argjson file_bytes "$ATTACHMENT_FILE_BYTES" --argjson max_files "$ATTACHMENT_MAX_FILES" \
    --argjson total_bytes "$ATTACHMENT_TOTAL_BYTES" "$ATTACHMENT_PLAN_JQ" 2>/dev/null)
  if [ -z "$_plan" ]; then
    printf 'stride: attachments %s: could not read the attachment list; nothing written\n' "$_stem" >&2
    return 0
  fi
  # .gitignore first, staged and renamed so a symlinked .gitignore is replaced
  # rather than written through.
  if ! mkdir -p "$_adir" 2>/dev/null || ! attachment_dir_ok "$_adir"; then
    printf 'stride: attachments %s: could not create .stride/attachments; nothing written\n' "$_stem" >&2
    return 0
  fi
  # A .gitignore that is a symlink is removed rather than renamed onto (mv
  # onto a link to a directory would move the temp INTO that directory); one
  # that is a directory refuses the run.
  [ -L "$_adir/.gitignore" ] && rm -f "$_adir/.gitignore" 2>/dev/null
  if [ -e "$_adir/.gitignore" ] && [ ! -f "$_adir/.gitignore" ]; then
    printf 'stride: attachments %s: .stride/attachments/.gitignore is not a regular file; nothing downloaded\n' "$_stem" >&2
    return 0
  fi
  # A missing .gitignore is created in place with noclobber (O_EXCL, never
  # through a link), so no staging file exists in the window before it; one
  # that already holds exactly '*' is left alone. Only a wrong one is staged.
  if [ ! -e "$_adir/.gitignore" ] && [ ! -L "$_adir/.gitignore" ]; then
    ( set -C; printf '*\n' > "$_adir/.gitignore" ) 2>/dev/null
  fi
  _tmp=""
  if printf '*\n' | cmp -s - "$_adir/.gitignore" 2>/dev/null && [ ! -L "$_adir/.gitignore" ]; then
    :
  elif ! _tmp=$(mktemp "$_adir/.gitignore.XXXXXX" 2>/dev/null) || ! printf '*\n' > "$_tmp" 2>/dev/null || ! mv -f "$_tmp" "$_adir/.gitignore" 2>/dev/null; then
    [ -n "$_tmp" ] && rm -f "$_tmp" 2>/dev/null
    printf 'stride: attachments %s: could not write .stride/attachments/.gitignore; nothing downloaded\n' "$_stem" >&2
    return 0
  fi
  # A re-claim replaces the directory. The old manifest goes FIRST, so a
  # reader never sees a manifest naming files that are already gone.
  if [ -d "$_tdir" ]; then
    rm -f "$_tdir/manifest.json" 2>/dev/null
    rm -rf "$_tdir" 2>/dev/null
  fi
  if ! mkdir "$_tdir" 2>/dev/null || ! attachment_dir_ok "$_tdir"; then
    printf 'stride: attachments %s: could not create the task directory; nothing downloaded\n' "$_stem" >&2
    return 0
  fi

  # The contract joins download paths to the configured API URL and nothing
  # else. Plain http is allowed only for a loopback API URL; anything else, or
  # no token, fetches nothing.
  _api=$(stride_heartbeat_auth_url)
  _api="${_api%/}"
  _tok=$(stride_heartbeat_auth_token)
  _proto=''
  case "$_api" in
    https://?*) _proto='=https' ;;
    http://*)
      if printf '%s' "$_api" | grep -Eq '^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]*)?$'; then
        _proto='=http'
      fi
      ;;
  esac
  [ -n "$_tok" ] || _proto=
  _ua=$(curl -q --version 2>/dev/null | head -n 1)
  _ua="${_ua#curl }"; _ua="${_ua%% *}"
  case "$_ua" in '' | *[!0-9.]*) _ua='8' ;; esac
  _ua="curl/$_ua"

  _budget=$(attachment_budget_seconds)
  # The manifest reports the contract budget; the deadline is ALSO held inside
  # the host's 900 s PostToolUse timeout ($SECONDS is this hook's own age),
  # because the before_doing section may have used up to 890 s of it and a
  # hook killed mid-download loses its stdout.
  _left=$(( 885 - SECONDS ))
  [ "$_left" -lt "$_budget" ] || _left="$_budget"
  _deadline=$(( $(date +%s) + _left ))
  while IFS="$(printf '\t')" read -r _idx _path _size _sha _local; do
    [ -n "$_idx" ] || continue
    _left=$(( _deadline - $(date +%s) ))
    if [ "$_left" -le 0 ]; then
      _results="${_results}${_idx} skipped time_budget"$'\n'
      continue
    fi
    _part=$(mktemp "$_tdir/.part.XXXXXX" 2>/dev/null) || _part=""
    if [ -z "$_part" ]; then
      _results="${_results}${_idx} failed transport"$'\n'
      continue
    fi
    # The body goes through `head -c <byte_size + 1>`, so no more than one
    # byte past the declared size ever reaches the disk, whatever curl's
    # version: before curl 8.4.0, --max-filesize does nothing for a body whose
    # length is not announced (chunked). The extra byte is how an over-long
    # body is told from an exact one. -w writes the status to curl's stderr
    # (%{stderr}), captured in its own file because stdout is the body; -s
    # without -S keeps curl's error text out of that file. A 0-byte entry
    # still gets --max-filesize 1, so no entry runs uncapped.
    if [ -z "$_proto" ]; then
      _code=000; _rc=6
    else
      _codef=$(mktemp "$_tdir/.code.XXXXXX" 2>/dev/null) || _codef=""
      if [ -z "$_codef" ]; then
        _code=000; _rc=6
      else
        printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -s --globoff $(stride_no_proxy "$_api") --proto "$_proto" \
          --max-time "$_left" --max-filesize "$(( _size > 0 ? _size : 1 ))" -A "$_ua" -H @- \
          -w '%{stderr}%{http_code}' -o - "$_api$_path" 2> "$_codef" \
          | head -c "$(( _size + 1 ))" > "$_part" 2>/dev/null
        _rc=${PIPESTATUS[1]}
        _code=$(cat "$_codef" 2>/dev/null)
        rm -f "$_codef" 2>/dev/null
      fi
    fi
    # The status decides first, so a 500 whose error body is longer than the
    # file is http_500 rather than size_mismatch (curl's --max-filesize trips
    # on the error body's Content-Length too). Within a 200, a body past
    # byte_size is size_mismatch however curl stopped (exit 63 is its own cap,
    # 23 the write error once head has closed the pipe); then 28 is the
    # per-request limit, which is whatever was left of the budget.
    _reason=""
    case "$_code" in
      200)
        _got=$(wc -c < "$_part" 2>/dev/null | tr -d ' ')
        case "$_got" in '' | *[!0-9]*) _got=0 ;; esac
        if [ "$_rc" -eq 63 ] || [ "$_got" -gt "$_size" ]; then
          _reason=size_mismatch
        elif [ "$_rc" -eq 28 ]; then
          _reason=time_budget
        elif [ "$_rc" -ne 0 ]; then
          _reason=transport
        elif [ "$_got" != "$_size" ]; then
          _reason=size_mismatch
        else
          _actual=$(attachment_sha256 "$_part")
          # No hash tool at all fails closed: an unverified file is never kept.
          [ -n "$_actual" ] && [ "$_actual" = "$_sha" ] || _reason=sha256_mismatch
        fi
        ;;
      [1-9][0-9][0-9]) _reason="http_$_code" ;;
      *)
        if [ "$_rc" -eq 28 ]; then _reason=time_budget; else _reason=transport; fi
        ;;
    esac
    if [ -z "$_reason" ] && mv -f "$_part" "$_tdir/$_local" 2>/dev/null; then
      _results="${_results}${_idx} downloaded -"$'\n'
    else
      rm -f "$_part" 2>/dev/null
      _results="${_results}${_idx} failed ${_reason:-transport}"$'\n'
    fi
  done <<EOF_PLAN
$(printf '%s' "$_plan" | jq -r 'to_entries[] | select(.value.status == "pending")
  | [(.key | tostring), .value.download_path, (.value.byte_size | floor | tostring),
     (.value.sha256 | if type == "string" and test("\\A[0-9a-f]{64}\\z") then . else "-" end),
     .value.local_file] | @tsv' 2>/dev/null)
EOF_PLAN

  # The manifest, LAST: staged in the task directory and renamed into place,
  # so its presence means every entry is settled. Compact, key order fixed by
  # the contract, one trailing LF, no timestamp of its own, no URL, no token.
  _tmeta=$(printf '%s' "$_task" | jq -c '{
      id: (.id | if type == "number" then . else null end),
      identifier: (.identifier | if type == "string" then . else null end)}' 2>/dev/null)
  [ -n "$_tmeta" ] || _tmeta='{"id":null,"identifier":null}'
  _tmp=$(mktemp "$_tdir/.manifest.XXXXXX" 2>/dev/null) || _tmp=""
  if [ -z "$_tmp" ]; then
    printf 'stride: attachments %s: could not stage manifest.json\n' "$_stem" >&2
    return 0
  fi
  if printf '%s' "$_plan" | jq -c \
      --arg results "$_results" --argjson task "$_tmeta" --argjson budget "$_budget" \
      --argjson file_bytes "$ATTACHMENT_FILE_BYTES" --argjson max_files "$ATTACHMENT_MAX_FILES" \
      --argjson total_bytes "$ATTACHMENT_TOTAL_BYTES" '
      ($results | split("\n") | map(select(length > 0) | split(" ")
        | {key: .[0], value: {status: .[1], reason: (if .[2] == "-" then null else .[2] end)}})
        | from_entries) as $r
      | {manifest_version: 1, task: $task,
         caps: {file_bytes: $file_bytes, files: $max_files, total_bytes: $total_bytes,
                budget_seconds: $budget},
         attachments: (to_entries | map(
           (.key | tostring) as $k
           | .value
           | if .status != "pending" then .
             elif $r[$k] then . + $r[$k]
             else . + {status: "failed", reason: "transport"} end
           | if .status == "downloaded" then . else .local_file = null end))}' \
      > "$_tmp" 2>/dev/null && mv -f "$_tmp" "$_tdir/manifest.json" 2>/dev/null; then
    :
  else
    rm -f "$_tmp" 2>/dev/null
    printf 'stride: attachments %s: could not write manifest.json\n' "$_stem" >&2
    return 0
  fi
  _ok=$(jq '[.attachments[] | select(.status == "downloaded")] | length' "$_tdir/manifest.json" 2>/dev/null)
  _skip=$(jq '[.attachments[] | select(.status == "skipped")] | length' "$_tdir/manifest.json" 2>/dev/null)
  _fail=$(jq '[.attachments[] | select(.status == "failed")] | length' "$_tdir/manifest.json" 2>/dev/null)
  printf 'stride: attachments %s: %s downloaded, %s skipped, %s failed\n' \
    "$_stem" "${_ok:-0}" "${_skip:-0}" "${_fail:-0}" >&2
  return 0
}

# (W2123) Loop-state helpers.
#
# Structurally keep response bodies, task free text and credentials out of the
# file: every string that reaches it must first match a conservative charset.
# A value that fails this is refused rather than sanitised — the file records
# two identifiers, and anything that is not identifier-shaped does not belong
# in it.
loop_state_safe() {
  [ -n "${1:-}" ] || return 1
  [ "${#1}" -le 64 ] || return 1
  case "$1" in
    *[!A-Za-z0-9_.:-]*) return 1 ;;
  esac
  return 0
}

# A payload describes a SUCCESSFUL completion only when it carries the two
# fields the state file is built from. Every non-success body the API emits
# (validation errors, 404s, 422s) lacks `.data` entirely, so this is the
# discriminator — curl has no `-f` here and the W2131 guard forbids `-o` and
# transformer pipes, so a 422 body always lands on stdout and would otherwise
# be indistinguishable from a success.
loop_state_payload_ok() {
  printf '%s' "${1:-}" | jq -e '
    try (
      (.data.identifier | type == "string" and length > 0)
      and (.data.needs_review | type == "boolean")
    ) catch false
  ' > /dev/null 2>&1
}

# Atomic and never fatal, copying write_hook_result's mechanics exactly: the
# temp file is created in the DESTINATION directory so the rename is same-fs,
# a failure at any point leaves no temp behind, and the function still returns
# 0. This is a gate input, not a correctness dependency — a completion must
# never fail because the loop state could not be recorded.
write_loop_state() {
  local _json="$1" _tmp
  # `mv` into a DIRECTORY succeeds by relocating the temp inside it, so the
  # failure branch below never runs: the record lands where no reader looks and
  # the temp survives indefinitely. Refuse any destination that exists and is
  # not a regular file, rather than assuming mv fails when it is unusable.
  if [ -e "$LOOP_STATE_FILE" ] && [ ! -f "$LOOP_STATE_FILE" ]; then
    printf 'stride-hook: loop-state path is not a regular file; not recording\n' >&2
    return 0
  fi
  stride_dir_make || {
    printf 'stride-hook: could not create .stride/ for the loop state; continuing\n' >&2
    return 0
  }
  _tmp=$(mktemp "$PROJECT_DIR/.stride/loop-state.XXXXXX" 2>/dev/null) || {
    printf 'stride-hook: could not stage the loop state; continuing\n' >&2
    return 0
  }
  if printf '%s\n' "$_json" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$LOOP_STATE_FILE" || {
      printf 'stride-hook: could not move the loop state into place; continuing\n' >&2
      rm -f "$_tmp" 2>/dev/null
    }
  else
    printf 'stride-hook: could not write the loop state; continuing\n' >&2
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W3261) Writes the SHA-256 hex of this session's id to .stride/.session-key,
# so the heartbeat path (which never reads stdin) can send the session signal.
# Only .session_id is read out of $INPUT, which also carries the tool input and
# so possibly a token; agent_id is never read, so a subagent's tool call keeps
# its parent's key and never becomes a session of its own. Only the hash is
# stored. Best-effort and silent.
write_session_key() {
  local _sid="" _key _file="$PROJECT_DIR/.stride/.session-key" _old="" _tmp _rest
  if [ "${HAS_JQ:-false}" = "true" ]; then
    _sid=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  else
    _rest="${INPUT#*\"session_id\"}"
    if [ "$_rest" != "$INPUT" ]; then
      _rest="${_rest#*:}"
      _rest="${_rest#*\"}"
      _sid="${_rest%%\"*}"
    fi
  fi
  [ -n "$_sid" ] || _sid="${CLAUDE_SESSION_ID:-}"
  stride_session_id_ok "$_sid" || return 0
  _key=$(stride_sha256_text "$_sid")
  [ "${#_key}" -eq 64 ] || return 0
  if [ -f "$_file" ]; then
    { IFS= read -r _old < "$_file"; } 2>/dev/null || :
    [ "$_old" = "$_key" ] && return 0
  fi
  stride_dir_make || return 0
  _tmp=$(mktemp "$_file.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$_key" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_file" || :
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

# (W3261) Records the env cache's task:claim pair in .stride/.heartbeat-completed
# once a completion has succeeded ($1 is the success payload). The heartbeat
# then treats that pair as no claim, so the cache kept for after_goal sends a
# session signal rather than a task heartbeat whose 409 would print the stop
# message. The next claim writes a new claim id, so the marker stops matching.
record_completed_claim() {
  local _out _tid _rest _cid _id _tmp _file="$PROJECT_DIR/.stride/.heartbeat-completed"
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid:$_cid" in
    *[!0-9:]* | :* | *:) return 0 ;;
  esac
  _id=$(printf '%s' "${1:-}" | jq -r '.data.id // empty | tostring' 2>/dev/null || echo "")
  [ "$_id" = "$_tid" ] || return 0
  stride_dir_make || return 0
  _tmp=$(mktemp "$_file.XXXXXX" 2>/dev/null) || return 0
  if printf '%s:%s\n' "$_tid" "$_cid" > "$_tmp" 2>/dev/null; then
    stride_state_commit "$_tmp" "$_file" || :
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  # (W3378) After the marker, so a waiting-signal worker still running is
  # stopped by its gate. No end is sent: completing the task ends the wait.
  rm -f "$PROJECT_DIR/.stride/.user-wait.$_tid.$_cid."* \
    "$PROJECT_DIR/.stride/.user-wait-on.$_tid.$_cid" 2>/dev/null
  return 0
}

# Self-gates on before_review — the hook that fires AFTER a /complete succeeds.
# Never writes to stdout: the D238 contract is that this script emits exactly
# one JSON document, so every diagnostic here goes to stderr.
record_loop_state_for_completion() {
  local _payload _src="" _ident _needs _sid _json

  # Both of these record nothing and are DELIBERATELY quiet, unlike the absent
  # body handled below. The first is not a completion at all, so there is
  # nothing to say about it. The second fires on every hook invocation on a
  # machine without jq, which would make the message constant noise rather than
  # a signal -- and a machine without jq cannot write the loop state by any
  # path, so the condition is a property of the install, not of this call.
  [ "${HOOK_NAME:-}" = "before_review" ] || return 0
  [ "${HAS_JQ:-false}" = "true" ] || return 0

  # Tier 1 — THIS call's payload, and deliberately NOT
  # extract_response_payload. That helper is canonical-file-first (D118) and
  # .stride/.last-api-response.json survives across calls, so on a truncated
  # 422 it resolves the previous CLAIM payload — which carries both fields —
  # and would record a completion that never happened. Same staleness shape as
  # D226, so this uses the same own-call primitive D226 does.
  _payload=$(unwrap_tool_response "$INPUT")
  if loop_state_payload_ok "$_payload"; then
    _src="$_payload"
  elif [ -n "${STRIDE_ROUTE_TASK_ID:-}" ] && loop_state_payload_ok "${RESPONSE_PAYLOAD:-}" \
    && printf '%s' "${RESPONSE_PAYLOAD:-}" | jq -e --arg tid "$STRIDE_ROUTE_TASK_ID" '
         try ((.hooks | type == "array") and ((.data.id | tostring) == $tid)) catch false
       ' > /dev/null 2>&1; then
    # Tier 2 — the harness truncated a large SUCCESS, so this call's own stdout
    # will not parse. Fall back to the canonical snapshot, but only when it
    # demonstrably belongs to THIS completion: `.hooks` is an array (a claim
    # carries singular `.hook`) and its task id equals the id this command
    # routed on. Both guards must hold, or the D226 staleness walks back in
    # through the fallback.
    #
    # WHY THE SNAPSHOT HOLDS THIS COMPLETION AND NOT THE LAST CLAIM — state it,
    # because omitting it has already led two readers to opposite wrong
    # conclusions: one that this block is unreachable dead weight, the other
    # that extract_response_payload's "saved to" branch covers the case
    # instead. Neither is right — but the reason has to be stated exactly,
    # because an earlier version of this comment overstated it and that
    # overstatement is what kept the guard's gap from being noticed: the code
    # appeared to say the case was already handled.
    #
    # WHAT IS FALSE: that the W2131 guard REQUIRES the tee. It does not. It
    # refuses only the shapes that take the body off stdout — `-o`/`--output`/
    # `-O`, a transformer pipe, and (W2174) a shell stdout redirect. A bare
    # completion curl with no tee at all is permitted.
    #
    # WHAT IS TRUE, AND WHY THE TEE STILL MATTERS: this branch is reached only
    # when the harness truncated a large success, and capture_canonical_response
    # deliberately declines to write a truncated payload (its `jq -e .` gate,
    # so that a truncated blob can never overwrite a good tee'd file). So on
    # exactly this path the fallback writer does NOT refresh the snapshot. With
    # a tee the snapshot is this response, written by the shell before the hook
    # ran. WITHOUT one, the snapshot still holds the PREVIOUS call's payload.
    # The tee is therefore load-bearing for the truncation fallback after all —
    # it is what lets Tier 2 record anything — even though nothing enforces it.
    #
    # WHICH MEANS TIER 2'S SAFETY DOES NOT REST ON THE TEE. It rests on the two
    # guards above, which are checked on every entry and refuse a snapshot that
    # cannot be shown to belong to this completion. That is precisely what
    # happened on D306: the completion was written with a redirect instead of a
    # tee, the snapshot still held the CLAIM, and Tier 2 correctly declined it
    # rather than recording a completion that never happened. The tee governs
    # whether Tier 2 can help; the guards govern whether it can be wrong.
    #
    # (The "saved to" branch cannot substitute: read_canonical_response runs
    # FIRST inside extract_response_payload, so a non-empty snapshot preempts
    # it.) Tier 2 is the only path that records anything on a harness-truncated
    # large success.
    _src="${RESPONSE_PAYLOAD:-}"
  fi
  # (W3261) A successful completion: this claim is no longer held.
  [ -n "$_src" ] && record_completed_claim "$_src"
  if [ -z "$_src" ]; then
    # A 422 legitimately records nothing, and announcing every failed
    # completion would be noise. An UNPARSABLE body is the different case: the
    # completion may well have succeeded server-side and the evidence is simply
    # lost, which is indistinguishable from "nothing to record" unless said.
    # `jq empty`, not `jq -e .`: -e sets its exit status from the VALUE, so a
    # body of `false` or `null` — both perfectly well-formed — would be
    # announced as unparsable, and an ABSENT body would exit 4 on no input and
    # be announced as a parse failure that never happened. `empty` fails only
    # on a genuine parse error, and the empty-body branch below keeps "no body
    # at all" out of a channel that claims a body failed to parse.
    #
    # A THIRD case, and the one this branch used to pass over in silence: no
    # body at all. That is not the 422 the paragraph above excuses -- a 422
    # arrives WITH a well-formed error body, which parses, records nothing, and
    # correctly says nothing. An absent body means the response never reached
    # this hook, so there was never anything to record, and the silence was
    # itself the defect: .stride/.loop-state.json is not written, and the Stop
    # gate reads a missing file as "nothing to gate on" and PERMITS the stop
    # (stride-stop-gate.sh, its no-loop-state branch). A session can then end
    # with claimable work still in Ready and nothing anywhere saying why. That
    # is what happened on D306, and the reason diagnosing it cost a full
    # session was that no channel reported it.
    #
    # The announcement fires for an ABSENT tool_response and for an
    # EMPTY-BUT-PRESENT one alike, deliberately. unwrap_tool_response collapses
    # both to the empty string, so this branch could not separate them without
    # re-reading $INPUT -- and it should not, because they are one condition
    # reached by two routes: no body got here, no loop state exists, and the
    # operator's fix is the same for both. There is nothing for the two to be
    # confused about when their treatment is identical.
    if [ -z "$_payload" ]; then
      printf 'stride-hook: no completion response reached this hook, so no loop state was recorded and the Stop gate cannot see this completion. Send the completion curl with its stdout intact: curl ... | tee "$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json"\n' >&2
    elif ! printf '%s' "$_payload" | jq empty > /dev/null 2>&1; then
      printf 'stride-hook: completion response was unparsable; no loop state recorded\n' >&2
    fi
    return 0
  fi

  _ident=$(printf '%s' "$_src" | jq -r '.data.identifier' 2>/dev/null || echo "")
  _needs=$(printf '%s' "$_src" | jq -r '.data.needs_review' 2>/dev/null || echo "")
  # Also deliberately quiet, and reachable only by a body that already passed
  # loop_state_payload_ok and then carried an unsafe identifier or a
  # non-boolean needs_review. A body that reaches here is a server contract
  # violation rather than an operator mistake, so there is no action to name --
  # unlike the absent body above, where the operator's own curl is both the
  # cause and the fix.
  loop_state_safe "$_ident" || return 0
  case "$_needs" in true|false) ;; *) return 0 ;; esac
  # (W3280) A needs_review task waits in Review still held, so its
  # before_review section reports outcomes; a no-review task is Done.
  if [ "$_needs" = "true" ]; then
    STRIDE_REVIEW_HELD_TID=$(printf '%s' "$_src" | jq -r '.data.id // empty | tostring' 2>/dev/null || echo "")
  fi

  # The session id is the ONLY field read out of $INPUT, which also carries the
  # Bearer token in .tool_input.command — never widen this read.
  _sid=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  [ -n "$_sid" ] || _sid="${CLAUDE_SESSION_ID:-}"
  loop_state_safe "$_sid" || _sid="unknown"

  _json=$(jq -nc \
    --arg ident "$_ident" \
    --argjson needs "$_needs" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg sid "$_sid" \
    '{identifier: $ident, needs_review: $needs, completed_at: $ts, session_id: $sid}' \
    2>/dev/null) || return 0
  # The last two quiet paths, and quiet because they are unreachable in
  # practice rather than because a message would be noise: $_needs is already
  # pinned to the literal true or false by the case above, and $_ident has
  # passed loop_state_safe, so this jq cannot fail on its inputs and cannot
  # produce empty output. They stay as belt and braces against a future edit
  # loosening one of those guards, which is the only way either could fire.
  [ -n "$_json" ] || return 0

  write_loop_state "$_json"
  return 0
}

# (D238) The after_goal section's structured result, stashed by
# run_after_goal_section so that emit_hook_stdout can emit ONE document. Declared
# here because `set -u` is active and the emitter reads it unconditionally.
AFTER_GOAL_JSON=""

# (D236) Sentinel for "attribution applies and this task owns NO commits" — as
# distinct from "no nested window applies", which is empty output. Cannot
# collide with a git range.
STRIDE_NO_OWN_COMMITS="__stride_no_own_commits__"

# (D255) Sentinel value for a TASK_OWNED_<id> record whose after_doing delta
# exceeded the 20-SHA cap. Consumers treat it EXACTLY like no-record (purity
# fallback) — never as a truncated list, which would mis-subtract.
STRIDE_OWNED_OVERFLOW="OVERFLOW"

# (D274) Open-window count at which the liveness sweep engages in
# select_kept_window_records. This is NOT an eviction cap: above it the
# selector drops only open windows it can PROVE dead, and keeps every open
# window it cannot. It inherits the pre-D274 cap's arithmetic (one less when
# the caller reserves a slot) so the point at which housekeeping engages is
# unchanged — only what happens there.
STRIDE_OPEN_WINDOW_SWEEP_AT=20
# (D255) Owned-commit delta state for the CURRENT completion, set by
# run_stride_section around the after_doing command loop and consumed once by
# finalize_after_doing's post-loop call. Declared for `set -u`.
SNAP_OWNED_H0=""
SNAP_OWNED_H1=""
SNAP_OWNED_LOOP_RAN=false
SNAP_OWNED_SET=""
SNAP_OWNED_RECORDED=false

# (D238) Set only on the doubly-degraded path where no stdout buffer could be
# created anywhere and the primary section therefore ran unbuffered. Declared at
# file scope because `set -u` is active.
PRIMARY_UNREDIRECTED=false

# (D220) Published by stride_route_command — the single source of truth for
# "which Stride lifecycle endpoint, if any, is this Bash call actually issuing?".
# Declared here because `set -u` is active and the after-goal gate reads
# STRIDE_ROUTE_ENDPOINT on every post-phase run.
STRIDE_ROUTE_ENDPOINT=""
STRIDE_ROUTE_HOOK=""
STRIDE_ROUTE_TASK_ID=""
# (W3280) The hook outcome state, declared for `set -u`. STRIDE_ACTIVITY_DOWN is
# set once a foreground activity post got no answer (a timeout or a refused
# connection), so the rest of this hook run sends no more step posts.
# STRIDE_REVIEW_HELD_TID is the task a needs_review completion left held, so
# its before_review section may report while the task waits in Review.
# STRIDE_ACTIVITY_SPENT_MS is the time this hook run's foreground activity
# posts took together, read from curl: they share one 2-second budget
# (stride_step_post). STRIDE_POST_MS is the last post's time and
# STRIDE_POST_MAX_S its curl limit in whole seconds.
STRIDE_ACTIVITY_DOWN=0
STRIDE_ACTIVITY_SPENT_MS=0
STRIDE_POST_MS=0
STRIDE_POST_MAX_S=2
STRIDE_REVIEW_HELD_TID=""
# (W3378) The HTTP status of the last activity post, 000 when it got no answer;
# only the waiting signal's worker reads it.
STRIDE_POST_CODE=""
STRIDE_GATE_TID=""
STRIDE_GATE_CID=""
STRIDE_OUTCOME_STEP=""
STRIDE_OUTCOME_TID=""
STRIDE_OUTCOME_CID=""
STRIDE_OUTCOME_ATTEMPT=""
STRIDE_OUTCOME_REVIEW=""
_SR_Q=""
_SR_REST=""
_SR_NL='
'
_SR_CR=$(printf '\r')

# --- Platform detection: delegate to PowerShell on native Windows ---
# Git Bash (OSTYPE=msys*) and WSL have full bash — run directly.
# Native Windows without bash (COMSPEC set, no OSTYPE) → delegate to .ps1
_delegate_to_ps1=false
if [ -z "${OSTYPE:-}" ] && [ -n "${COMSPEC:-}" ]; then
  _delegate_to_ps1=true
fi

if [ "$_delegate_to_ps1" = "true" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  PS1_SCRIPT="$SCRIPT_DIR/stride-hook.ps1"
  # (W3378) The waiting hooks run on PermissionRequest and Stop, where exit 2
  # would refuse the prompt or block the stop: silent, and always 0.
  case "$PHASE" in
    user-wait | user-wait-end | user-wait-stop)
      [ -f "$PS1_SCRIPT" ] && command -v powershell.exe > /dev/null 2>&1 \
        && powershell.exe -ExecutionPolicy Bypass -File "$PS1_SCRIPT" "$PHASE" > /dev/null 2>&1
      exit 0
      ;;
  esac
  if [ ! -f "$PS1_SCRIPT" ]; then
    echo "stride-hook.sh: Windows detected but stride-hook.ps1 not found at $PS1_SCRIPT" >&2
    exit 2
  fi
  if ! command -v powershell.exe > /dev/null 2>&1; then
    echo "stride-hook.sh: Windows detected but powershell.exe not found in PATH" >&2
    exit 2
  fi
  exec powershell.exe -ExecutionPolicy Bypass -File "$PS1_SCRIPT" "$PHASE"
fi

# --- (W3188) Heartbeat-only path ---------------------------------------------
# hooks.json runs `stride-hook.sh heartbeat` before every tool call and
# `stride-hook.sh heartbeat-post` after it (W3189), a subagent's
# included, so a working agent keeps its task's signal fresh with no background
# process and no instruction it could skip. This block sits ABOVE every other
# definition on purpose: bash parses a script as it runs it, so the heartbeat
# exits having parsed about a thousand lines rather than nearly eight thousand.
#
# THIS PATH NEVER READS STDIN. The hook input carries the tool input, and the
# tool input can hold a token. Nothing below touches fd 0; the post goes out
# with </dev/null. The dispatch at the end of the block returns before the
# `INPUT=$(cat)` far below. (W3405) One exception, after the post: while a turn's
# wait is on, the waiting signal takes the event name and the agent id from the
# input, inside jq.
#
# What it does, in order, each step cheap enough to run on every tool call:
#   1. No .stride.md, or STRIDE_LIVE_REPORTING off: exit.
#   2. Both stamps (.stride/.heartbeat-last and, W3261,
#      .stride/.session-signal-last) are 60 s old or less: exit.
#   3. Decide whether a claim is held (W3261, the no-claim rule): the env
#      cache names a numeric task with a TASK_CLAIM_ID, a 409 has not stopped
#      that task:claim pair (.stride/.heartbeat-stopped), and no successful
#      completion recorded it (.stride/.heartbeat-completed). An older
#      server's claim response carries no claim_id, so it never holds one.
#   4. A `live_reporting: off` line in .stride.md: exit.
#   5. No usable API URL and token in .stride_auth.md: exit. Only that file is
#      read, never the tool input and never a URL from task content.
#   6. Claim held: when .heartbeat-last is due, write the new stamp, then post
#      the task heartbeat in the background with a 2-second curl timeout.
#   7. (W3261) No claim: when .session-signal-last is due and a session key
#      exists, write that stamp, then post POST /api/agent_sessions/signal the
#      same way. The key is the SHA-256 hex of the runtime session id, taken
#      from CLAUDE_SESSION_ID or from .stride/.session-key, which the
#      stdin-reading Bash path writes; the raw id never leaves the machine.
#      The activity (after_review or after_goal) is named only by the
#      in-process call run_stride_section makes between section commands.
#   A failed or slow post is logged to .stride/heartbeat.log; it never fails
#   or delays the tool call.
#
# stride-hook.ps1 carries the same path, and both send the same request bytes:
# method, path, Content-Type, User-Agent, Authorization and body.

STRIDE_HEARTBEAT_INTERVAL=60
STRIDE_HEARTBEAT_UA='curl/8.0 (stride-heartbeat)'
# (W3189) The fixed text an agent receives once its claim is gone. ASCII on
# purpose: stride-hook.ps1 has no BOM, so Windows PowerShell 5.1 would misread
# an em dash, and both twins must print the same bytes. Nothing from the
# server's response is ever added to it.
STRIDE_STOP_NOTICE='this task is no longer yours - stop and run the next-task step'

# True when STRIDE_LIVE_REPORTING turns reporting off: 0, false, off or no, in
# any case. Unset or anything else leaves it on (decision 20: no feature flag).
stride_live_reporting_env_off() {
  case "${STRIDE_LIVE_REPORTING:-}" in
    0 | [Ff][Aa][Ll][Ss][Ee] | [Oo][Ff][Ff] | [Nn][Oo]) return 0 ;;
  esac
  return 1
}

# True when .stride.md holds a `live_reporting: off` line (or false, no, 0)
# outside a ``` fence. Fenced lines are hook commands, never settings.
stride_live_reporting_file_off() {
  [ -f "$STRIDE_MD" ] || return 1
  LC_ALL=C awk '
    /^[ \t]*```/ { fence = !fence; next }
    !fence {
      line = tolower($0)
      sub(/\r$/, "", line)
      if (line ~ /^live_reporting:[ \t]*(off|false|no|0)[ \t]*$/) { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }
  ' "$STRIDE_MD" 2>/dev/null
}

# Prints TASK_ID, TASK_CLAIM_ID and AGENT_NAME from the env cache, one per
# line, each empty when absent. Quote-aware: a multi-line TASK_DESCRIPTION is
# task text, so a continuation line inside it that reads `TASK_ID='1'` is a
# forgery and is skipped. Only single-line values with no embedded quote are
# taken; the last top-level record wins, as `source` would have it.
stride_heartbeat_read_cache() {
  LC_ALL=C awk -v q="'" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    function val(s,   v) {
      v = substr(s, index(s, "=") + 1)
      sub(/\r$/, "", v)
      if (length(v) >= 2 && substr(v, 1, 1) == q && substr(v, length(v), 1) == q) {
        v = substr(v, 2, length(v) - 2)
        if (index(v, q) == 0) return v
      }
      return ""
    }
    BEGIN { inq = 0; esc = 0 }
    {
      if (!inq) {
        if (substr($0, 1, 8) == "TASK_ID=") tid = val($0)
        else if (substr($0, 1, 14) == "TASK_CLAIM_ID=") cid = val($0)
        else if (substr($0, 1, 11) == "AGENT_NAME=") agent = val($0)
      }
      scan($0)
    }
    # A closing "." line, so an empty AGENT_NAME survives the strip of
    # trailing newlines by command substitution and cannot shift the claim
    # id into its place.
    END { printf "%s\n%s\n%s\n.\n", tid, cid, agent }
  ' "$ENV_CACHE" 2>/dev/null
}

# True (0) when a heartbeat is due: the stamp is missing, unreadable, not a
# number, more than STRIDE_HEARTBEAT_INTERVAL seconds old, or in the future
# (a future stamp would otherwise silence the heartbeat until the clock caught
# up, so it costs at most one extra post and is rewritten).
stride_heartbeat_due() {
  local _stamp="$1" _now="$2" _last="" _age
  [ -f "$_stamp" ] || return 0
  { IFS= read -r _last < "$_stamp"; } 2>/dev/null || :
  _last=${_last%$'\r'}
  case "$_last" in
    '' | *[!0-9]*) return 0 ;;
  esac
  [ "${#_last}" -le 12 ] || return 0
  _age=$(( _now - _last ))
  [ "$_age" -gt "$STRIDE_HEARTBEAT_INTERVAL" ] && return 0
  [ "$_age" -lt 0 ] && return 0
  return 1
}

# The plugin version from .claude-plugin/plugin.json beside this script, or
# empty. Read with sed rather than jq, which may be missing.
stride_plugin_version() {
  local _dir _manifest _v=""
  _dir=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd) || return 0
  _manifest="$_dir/../.claude-plugin/plugin.json"
  [ -f "$_manifest" ] || return 0
  _v=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*$/\1/p' "$_manifest" 2>/dev/null | head -n 1)
  case "$_v" in
    '' | *[!0-9A-Za-z.+-]*) return 0 ;;
  esac
  [ "${#_v}" -le 40 ] || return 0
  printf '%s' "$_v"
}

# The request body: compact JSON in a fixed key order, built by hand so the
# PowerShell twin can produce the same bytes. agent_name and client are left
# out rather than escaped when their value is outside a JSON-safe charset.
# (W3273) $4, optional, is the events list without its brackets, for a step
# event; the heartbeat passes none and its bytes are unchanged.
stride_heartbeat_body() {
  local _cid="$1" _agent="$2" _ver="$3" _events="${4:-}" _body
  [ -n "$_events" ] || _events='{"step":"heartbeat"}'
  _body="{\"claim_id\":$_cid"
  case "$_agent" in
    '' | *[!A-Za-z0-9\ ._:\(\)/+-]*) : ;;
    *) [ "${#_agent}" -le 255 ] && _body="$_body,\"agent_name\":\"$_agent\"" ;;
  esac
  _body="$_body,\"events\":[$_events]"
  [ -n "$_ver" ] && _body="$_body,\"client\":{\"plugin\":\"stride\",\"version\":\"$_ver\"}"
  printf '%s}' "$_body"
}

# (D599) curl's options that keep a request to this computer out of a proxy,
# for an http address only: the resolvers let http through for this computer
# alone, and --noproxy would replace the user's own no_proxy list for https.
# Used unquoted, so that it adds two arguments or none.
stride_no_proxy() {
  case "$1" in http://*) printf '%s' '--noproxy localhost,127.0.0.1' ;; esac
}

# The production API URL and token from .stride_auth.md, and nothing else: no
# fallback to the tool input, whose text a project can shape. Every request
# this script makes takes them from here (D599), and a caller that gets an
# empty URL or token sends nothing. Each is validated so a CR or LF can never
# reach a header.
stride_heartbeat_auth_url() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _url=""
  [ -f "$_auth" ] || return 0
  _url=$(grep -E '\*\*API URL:\*\*' "$_auth" 2>/dev/null | grep -oE '`https?://[^`]*|https?://[^`<>)"[:space:]]+' | head -n 1 | tr -d '`')
  _url=${_url%/}
  printf '%s' "$_url" | grep -qE '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' || return 0
  # Plain http only to a loopback API: the token rides in every heartbeat, so
  # it never crosses a network in clear. The host is anchored exactly, as the
  # attachment fetch anchors it (that rule also admits [::1], which this URL
  # charset cannot carry), with an optional port and path; a prefix match
  # would admit a DNS name such as 127.0.0.1.example.com.
  case "$_url" in
    https://*) ;;
    *) printf '%s' "$_url" | grep -qE '^http://(localhost|127\.0\.0\.1)(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$' || return 0 ;;
  esac
  printf '%s' "$_url"
}

stride_heartbeat_auth_token() {
  local _auth="$PROJECT_DIR/.stride_auth.md" _tok=""
  [ -f "$_auth" ] || return 0
  _tok=$(grep -E '\*\*API Token:\*\*' "$_auth" 2>/dev/null | grep -oE '`[^`]+`' | head -n 1 | tr -d '`')
  case "$_tok" in
    '' | *[!A-Za-z0-9._~+/=-]*) return 0 ;;
  esac
  printf '%s' "$_tok"
}

# One line to .stride/heartbeat.log, which is rotated once past 64 KiB. Only
# fixed fields are ever written: task id, HTTP status, curl exit and a server
# error code of [a-z_]. Never the token, a header or a response body.
stride_heartbeat_log() {
  local _dir="$PROJECT_DIR/.stride" _log _size
  _log="$_dir/heartbeat.log"
  stride_dir_make || return 0
  if [ -f "$_log" ]; then
    _size=$(wc -c < "$_log" 2>/dev/null | tr -d ' ')
    case "$_size" in
      '' | *[!0-9]*) : ;;
      *) [ "$_size" -gt 65536 ] && stride_state_commit "$_log" "$_log.1" ;;
    esac
  fi
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" "$1" \
    | stride_state_append "$_log" || :
}

# (W3189) True for the 409 codes that mean this agent no longer holds the
# claim. Any other 409 still stops the heartbeat, with no notice.
stride_heartbeat_stop_code_notifies() {
  case "$1" in
    claim_released | claim_expired | not_claim_holder) return 0 ;;
  esac
  return 1
}

# (W3189) Leaves .stride/.heartbeat-notice holding "tid:cid code", written to a
# temp file and moved so a reader never sees half a line.
stride_heartbeat_record_notice() {
  printf '%s:%s %s\n' "$1" "$2" "$3" | stride_state_write "$PROJECT_DIR/.stride/.heartbeat-notice" || :
  return 0
}

# (W3189) The one line the PostToolUse heartbeat prints for a stop notice:
# exit 0 with additionalContext for the model and systemMessage for the user.
# No decision or continue key, so the tool call is never blocked.
stride_heartbeat_stop_json() {
  printf '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"%s"},"systemMessage":"%s"}\n' \
    "$STRIDE_STOP_NOTICE" "$STRIDE_STOP_NOTICE"
}

# (W3189) Hands a pending stop notice to the agent exactly once. The notice is
# claimed by renaming it, so of two heartbeats racing only one prints. It is
# printed only while the env cache still names the same task:claim pair; a
# notice for an older claim (the task was claimed again since) is dropped.
# Runs before the due check and whatever STRIDE_LIVE_REPORTING says: a notice
# exists only because a heartbeat went out, and the agent must still stop.
stride_heartbeat_deliver_notice() {
  local _dir="$PROJECT_DIR/.stride" _notice _taken _line="" _pair _out _tid _rest _cid
  _notice="$_dir/.heartbeat-notice"
  [ -f "$_notice" ] || return 0
  stride_dir_ok || return 0
  _taken="$_dir/.heartbeat-notice-taken.$$"
  [ ! -e "$_taken" ] && [ ! -L "$_taken" ] || return 0
  mv "$_notice" "$_taken" 2>/dev/null || return 0
  { IFS= read -r _line < "$_taken"; } 2>/dev/null || :
  rm -f "$_taken" 2>/dev/null
  _line=${_line%$'\r'}
  _pair=${_line%% *}
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  [ -n "$_tid" ] && [ -n "$_cid" ] || return 0
  [ "$_pair" = "$_tid:$_cid" ] || return 0
  stride_heartbeat_stop_json
  return 0
}

# (W3280) curl's %{time_total} ($1, seconds with a fraction) as whole
# milliseconds, or 0 when it is not a number.
stride_seconds_to_ms() {
  local _s="${1%%.*}" _f=""
  case "$1" in *.*) _f=${1#*.} ;; esac
  _f="${_f}000"
  _f=${_f:0:3}
  case "$_s" in '' | *[!0-9]*) printf '0'; return 0 ;; esac
  case "$_f" in *[!0-9]*) printf '0'; return 0 ;; esac
  [ "${#_s}" -le 6 ] || { printf '0'; return 0; }
  printf '%s' $(( 10#$_s * 1000 + 10#$_f ))
}

# The post itself, run in the background by stride_heartbeat_main. The token
# reaches curl on stdin (-H @-), never in its argv, the stride-wait.sh pattern.
# (W3273) $6, optional, is the step a step event reports (claim or complete):
# its log lines name it, and an accepted step post also refreshes the heartbeat
# stamp, since it proved the claim alive just as a heartbeat would.
# (W3280) $7, optional, is `nonotice`: a 409 then stops the pair as usual but
# leaves no stop notice, for a before_review post after a completion. A post
# that gets no answer sets STRIDE_ACTIVITY_DOWN, and every post sets
# STRIDE_POST_MS to the time curl took; only a foreground call carries either
# back to this hook run. Its curl limit is STRIDE_POST_MAX_S seconds (2 unless
# stride_step_post lowers it).
stride_heartbeat_send() {
  local _tid="$1" _cid="$2" _body="$3" _url="$4" _tok="$5" _label="${6:-}" _notice="${7:-}"
  local _dir="$PROJECT_DIR/.stride" _resp _bodyf _code _rc _err _who _now _w _max
  _max=${STRIDE_POST_MAX_S:-2}
  case "$_max" in 1 | 2) : ;; *) _max=2 ;; esac
  STRIDE_POST_MS=0
  _who="task=$_tid${_label:+ step=$_label}"
  command -v curl > /dev/null 2>&1 || { stride_heartbeat_log "$_who error=curl_missing"; return 0; }
  _resp=$(umask 077 && mktemp "$_dir/.heartbeat-resp.XXXXXX" 2>/dev/null) || return 0
  # (W3273) The body reaches curl from a 0600 file, never its argv: a step
  # post's body holds agent-written reasons, which argv would show to any
  # local user listing processes for as long as the post runs.
  _bodyf=$(umask 077 && mktemp "$_dir/.heartbeat-body.XXXXXX" 2>/dev/null) || { rm -f "$_resp"; return 0; }
  printf '%s' "$_body" > "$_bodyf" 2>/dev/null || { rm -f "$_resp" "$_bodyf"; return 0; }
  _w=$(printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -sS --globoff $(stride_no_proxy "$_url") --proto '=http,https' \
    --connect-timeout "$_max" --max-time "$_max" -X POST -A "$STRIDE_HEARTBEAT_UA" \
    -H 'Content-Type: application/json' -H @- --data-binary "@$_bodyf" \
    -o "$_resp" -w '%{http_code} %{time_total}' "$_url/api/tasks/$_tid/activity" 2>/dev/null)
  _rc=$?
  rm -f "$_bodyf" 2>/dev/null
  _code=${_w%% *}
  case "$_w" in *' '*) STRIDE_POST_MS=$(stride_seconds_to_ms "${_w#* }") ;; esac
  case "$_code" in
    [0-9][0-9][0-9]) : ;;
    *) _code=000 ;;
  esac
  STRIDE_POST_CODE=$_code
  [ "$_code" = "000" ] && STRIDE_ACTIVITY_DOWN=1
  _err=$(grep -oE '"error"[[:space:]]*:[[:space:]]*"[a-z_]{1,40}"' "$_resp" 2>/dev/null | head -n 1 | sed 's/.*"\([a-z_]*\)"$/\1/')
  case "$_code" in
    2[0-9][0-9])
      rm -f "$_dir/.heartbeat-404" 2>/dev/null
      # The directive is read and ignored while it is null (design section 14.1).
      grep -qE '"directive"[[:space:]]*:[[:space:]]*null' "$_resp" 2>/dev/null \
        || stride_heartbeat_log "$_who http=$_code directive_ignored"
      if [ -n "$_label" ]; then
        _now=$(date +%s 2>/dev/null)
        case "$_now" in
          '' | *[!0-9]*) : ;;
          *) stride_heartbeat_stamp "$_dir/.heartbeat-last" "$_now" || : ;;
        esac
      fi
      ;;
    404)
      # An older server has no activity route: say so once, not every minute.
      if [ ! -f "$_dir/.heartbeat-404" ]; then
        stride_state_write "$_dir/.heartbeat-404" < /dev/null || :
        stride_heartbeat_log "$_who http=404 error=${_err:-not_found} (logged once)"
      fi
      ;;
    409)
      # The claim is gone (released, expired or another holder's): stop for
      # this task:claim pair, so a completed task is not posted every minute.
      # (W3189) The three claim-gone codes also leave a notice the next
      # PostToolUse heartbeat hands to the agent as its stop message.
      [ "$_notice" != "nonotice" ] && stride_heartbeat_stop_code_notifies "$_err" \
        && stride_heartbeat_record_notice "$_tid" "$_cid" "$_err"
      printf '%s:%s\n' "$_tid" "$_cid" | stride_state_write "$_dir/.heartbeat-stopped" || :
      stride_heartbeat_log "$_who http=409 error=${_err:-conflict} stopped"
      ;;
    *)
      stride_heartbeat_log "$_who http=$_code curl_exit=$_rc${_err:+ error=$_err}"
      ;;
  esac
  rm -f "$_resp" 2>/dev/null
  return 0
}

# (W3261) SHA-256 of a string as 64 lowercase hex characters, or empty when no
# tool exists. The string reaches the tool on stdin, never in its argv.
stride_sha256_text() {
  local _out=""
  if command -v shasum > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | shasum -a 256 2>/dev/null) || _out=""
  elif command -v sha256sum > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | sha256sum 2>/dev/null) || _out=""
  elif command -v openssl > /dev/null 2>&1; then
    _out=$(printf '%s' "$1" | openssl dgst -sha256 -r 2>/dev/null) || _out=""
  fi
  _out="${_out%%[!0-9a-fA-F]*}"
  [ "${#_out}" -eq 64 ] || return 0
  printf '%s' "$_out" | tr 'A-F' 'a-f'
}

# (W3261) True when a runtime session id is safe to hash: 1 to 64 characters
# of [A-Za-z0-9_.:-], the loop-state charset.
stride_session_id_ok() {
  [ -n "${1:-}" ] || return 1
  [ "${#1}" -le 64 ] || return 1
  case "$1" in
    *[!A-Za-z0-9_.:-]*) return 1 ;;
  esac
  return 0
}

# (W3261) The session key: the SHA-256 hex of the runtime session id, never the
# id itself. CLAUDE_SESSION_ID wins, because it belongs to this process; else
# the hash the stdin-reading Bash path left in .stride/.session-key. This path
# never reads the hook input, so it cannot read .session_id itself.
stride_session_key() {
  local _key="" _file="$PROJECT_DIR/.stride/.session-key"
  if stride_session_id_ok "${CLAUDE_SESSION_ID:-}"; then
    _key=$(stride_sha256_text "$CLAUDE_SESSION_ID")
  elif [ -f "$_file" ]; then
    { IFS= read -r _key < "$_file"; } 2>/dev/null || :
    _key=${_key%$'\r'}
  fi
  case "$_key" in
    *[!0-9a-f]*) return 0 ;;
  esac
  [ "${#_key}" -eq 64 ] || return 0
  printf '%s' "$_key"
}

# (W3261) The session-signal body: compact JSON in a fixed key order, built by
# hand as stride_heartbeat_body is, so the PowerShell twin sends the same bytes.
stride_session_signal_body() {
  local _key="$1" _agent="$2" _activity="$3" _ver="$4" _body
  _body="{\"session_key\":\"$_key\""
  case "$_agent" in
    '' | *[!A-Za-z0-9\ ._:\(\)/+-]*) : ;;
    *) [ "${#_agent}" -le 255 ] && _body="$_body,\"agent_name\":\"$_agent\"" ;;
  esac
  case "$_activity" in
    after_review | after_goal) _body="$_body,\"activity\":\"$_activity\"" ;;
  esac
  [ -n "$_ver" ] && _body="$_body,\"client\":{\"plugin\":\"stride\",\"version\":\"$_ver\"}"
  printf '%s}' "$_body"
}

# (W3261) The session signal itself, run in the background. Same curl, the
# same User-Agent and the token on stdin, as stride_heartbeat_send. It never
# writes a stop notice and never stops anything: a session has no claim to lose.
stride_session_signal_send() {
  local _body="$1" _url="$2" _tok="$3"
  local _dir="$PROJECT_DIR/.stride" _resp _code _rc _err
  command -v curl > /dev/null 2>&1 || { stride_heartbeat_log "signal error=curl_missing"; return 0; }
  _resp=$(umask 077 && mktemp "$_dir/.heartbeat-resp.XXXXXX" 2>/dev/null) || return 0
  _code=$(printf 'Authorization: Bearer %s\n' "$_tok" | curl -q -sS --globoff $(stride_no_proxy "$_url") --proto '=http,https' \
    --connect-timeout 2 --max-time 2 -X POST -A "$STRIDE_HEARTBEAT_UA" \
    -H 'Content-Type: application/json' -H @- --data-binary "$_body" \
    -o "$_resp" -w '%{http_code}' "$_url/api/agent_sessions/signal" 2>/dev/null)
  _rc=$?
  case "$_code" in
    [0-9][0-9][0-9]) : ;;
    *) _code=000 ;;
  esac
  _err=$(grep -oE '"error"[[:space:]]*:[[:space:]]*"[a-z_]{1,40}"' "$_resp" 2>/dev/null | head -n 1 | sed 's/.*"\([a-z_]*\)"$/\1/')
  case "$_code" in
    2[0-9][0-9])
      rm -f "$_dir/.session-signal-404" 2>/dev/null
      grep -qE '"directive"[[:space:]]*:[[:space:]]*null' "$_resp" 2>/dev/null \
        || stride_heartbeat_log "signal http=$_code directive_ignored"
      ;;
    404)
      # An older server has no signal route: say so once, not every minute.
      if [ ! -f "$_dir/.session-signal-404" ]; then
        # Through a temp file and a rename, so a planted symlink is replaced,
        # never followed.
        stride_heartbeat_stamp "$_dir/.session-signal-404" 1 || :
        stride_heartbeat_log "signal http=404 error=${_err:-not_found} (logged once)"
      fi
      ;;
    *)
      stride_heartbeat_log "signal http=$_code curl_exit=$_rc${_err:+ error=$_err}"
      ;;
  esac
  rm -f "$_resp" 2>/dev/null
  return 0
}

# (W3261) Writes $2 to the stamp file $1 through a temp file and a rename.
# Fails (1) when it cannot, so the caller sends nothing.
stride_heartbeat_stamp() {
  local _tmp
  stride_dir_make || return 1
  _tmp=$(mktemp "$1.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$2" > "$_tmp" 2>/dev/null || ! stride_state_commit "$_tmp" "$1"; then
    rm -f "$_tmp" 2>/dev/null
    return 1
  fi
  return 0
}

# (W3274) Defined up here, above the early step and heartbeat dispatches, so
# the agent-step path can time a subagent dispatch without parsing the rest.
# (W1455) Portable millisecond clock. GNU date supports %N (nanoseconds);
# BSD/macOS date prints a literal trailing 'N', so probe once and fall back
# to perl Time::HiRes (ships with macOS), then to whole-second granularity
# times 1000. STRIDE_HOOK_TIME_SOURCE forces the source for tests:
# ns|perl|seconds.
STRIDE_TIME_SOURCE_RESOLVED=""
resolve_time_source() {
  if [ -z "$STRIDE_TIME_SOURCE_RESOLVED" ]; then
    case "${STRIDE_HOOK_TIME_SOURCE:-}" in
      ns|perl|seconds) STRIDE_TIME_SOURCE_RESOLVED="${STRIDE_HOOK_TIME_SOURCE}" ;;
      *)
        if [[ "$(date +%s%N 2>/dev/null)" =~ ^[0-9]+$ ]]; then
          STRIDE_TIME_SOURCE_RESOLVED="ns"
        elif command -v perl >/dev/null 2>&1 && \
             [[ "$(perl -MTime::HiRes=time -e 'printf "%d", time()*1000' 2>/dev/null)" =~ ^[0-9]+$ ]]; then
          STRIDE_TIME_SOURCE_RESOLVED="perl"
        else
          STRIDE_TIME_SOURCE_RESOLVED="seconds"
        fi ;;
    esac
  fi
  printf '%s' "$STRIDE_TIME_SOURCE_RESOLVED"
}

# Current wall-clock time in integer milliseconds via the resolved source.
# Callers invoke this through $(now_ms), a subshell — so the cache only
# helps when the PARENT shell warmed it first (run_stride_section does)
# and the subshell inherits the resolved value.
now_ms() {
  resolve_time_source > /dev/null
  case "$STRIDE_TIME_SOURCE_RESOLVED" in
    ns)
      local _ns
      _ns=$(date +%s%N)
      printf '%s' $(( _ns / 1000000 ))
      ;;
    perl)
      perl -MTime::HiRes=time -e 'printf "%d", time()*1000'
      ;;
    *)
      printf '%s' $(( $(date +%s) * 1000 ))
      ;;
  esac
}

# (W3273) The workflow_steps names a skipped step event may carry: the steps the
# server accepts. after_doing and before_review are workflow_steps names too,
# but they are hook steps: the section runner reports them live as hook
# outcomes (W3280), so a skipped event for one would only contradict that.
STRIDE_STEP_EVENT_NAMES='["explorer","planner","implementation","reviewer"]'

# (W3273) The skipped events for completion payload file $1, as compact JSON
# objects joined by commas, or nothing: one per workflow_steps entry with
# dispatched false whose name is an accepted step, in payload order, at most
# 19 (with complete started a request holds at most 20). Keys in a fixed order:
# step, state, reason_code (only one of the six codes), reason (only a string,
# cut by word_cut at 200 code points, as the server counts; jq slices a string by
# code point whatever the locale; left out when no whole word fits). jq's escaping is the canon the PowerShell twin
# writes by hand. A payload that is not valid UTF-8 is outside the canon: jq
# replaces its bad bytes with U+FFFD, which the twin need not match.
stride_step_skipped_events() {
  [ -n "${1:-}" ] && [ -f "$1" ] || return 0
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r --argjson names "$STRIDE_STEP_EVENT_NAMES" --argjson codes "$STRIDE_STEP_REASON_CODES" "$STRIDE_JQ_WORD_CUT"'
    if type == "object" and (.workflow_steps | type) == "array" then
      [ .workflow_steps[]
        | select(type == "object" and .dispatched == false and (.name | type) == "string")
        | select(.name as $n | ($names | index([$n])) != null)
        | {step: .name, state: "skipped"}
          + (if (.reason_code | type) == "string" and ((.reason_code as $c | $codes | index([$c])) != null)
             then {reason_code: .reason_code} else {} end)
          + (if (.reason | type) == "string"
             then (.reason | word_cut) as $r | (if $r == "" and .reason != "" then {} else {reason: $r} end)
             else {} end)
      ] | .[0:19] | map(tojson) | join(",")
    else empty end' "$1" 2>/dev/null
  return 0
}

# (W3273) Creates the sent marker for step $3 of task $1, claim $2, and fails
# when it already exists, so of two tool calls racing the same step only one
# sends it. noclobber opens with O_EXCL, so a planted symlink fails the create
# rather than being followed. The marker is made after every gate and before
# the post: a failed post is not retried, as reporting is best effort.
stride_step_mark() {
  local _dir="$PROJECT_DIR/.stride"
  stride_dir_make || return 1
  [ ! -L "$_dir/.step-sent.$1.$2.$3" ] && ( set -C; : > "$_dir/.step-sent.$1.$2.$3" ) 2>/dev/null
}

# (W3273) Posts one step event request: step $2 (claim or complete) for task $1,
# with events $3 (a list without brackets), in the background when $4 is bg and
# in the foreground otherwise, bounded by the same 2-second curl limit as the
# heartbeat. $5, optional, is the claim id the caller expects. Every gate the
# heartbeat has applies, and the task and claim ids come from the env cache: a
# task id that does not match it, a pair that a 409 stopped or a completion
# recorded, a missing auth file or an opt-out sends nothing. Never fails.
# (W3274) $6, optional, names the sent marker, the step by default; `-` makes
# none, for a dispatch that has no tool_use_id to tell it apart.
# (W3280) $7, optional, is `review`: a before_review outcome after a
# needs_review completion, which passes the completed-claim gate and whose 409
# leaves no stop notice (stride_step_gate).
stride_step_post() {
  local _want="$1" _step="$2" _events="$3" _mode="$4" _want_cid="${5:-}" _mark="${6:-$2}" _review="${7:-}"
  local _tid _cid _url _tok _body _notice=""
  stride_step_gate "$_want" "$_want_cid" "$_review" || return 0
  _tid=$STRIDE_GATE_TID
  _cid=$STRIDE_GATE_CID
  _url=$(stride_heartbeat_auth_url)
  _tok=$(stride_heartbeat_auth_token)
  [ -n "$_url" ] && [ -n "$_tok" ] || return 0
  [ -n "$_review" ] && _notice=nonotice
  if [ "$_mark" != "-" ]; then
    stride_step_mark "$_tid" "$_cid" "$_mark" || return 0
  fi
  # A step post names no agent (the heartbeat already does): it carries the
  # claim id, the events and the plugin version only.
  _body=$(stride_heartbeat_body "$_cid" "" "$(stride_plugin_version)" "$_events")
  if [ "$_mode" = "bg" ]; then
    # Every fd redirected, as for the heartbeat: a child holding the caller's
    # stdout would make the caller wait for the post after all.
    ( stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" "$_step" "$_notice" ) < /dev/null > /dev/null 2>&1 &
  else
    # (W3280) The foreground posts of one hook run share one 2-second budget:
    # each may take the whole seconds left of it (at most 2), and once less
    # than one second is left the run posts no more steps. So a slow server
    # that still answers delays the hook by 2 seconds at most, as a server
    # that never answers does.
    STRIDE_POST_MAX_S=$(( (2000 - STRIDE_ACTIVITY_SPENT_MS) / 1000 ))
    [ "$STRIDE_POST_MAX_S" -gt 2 ] && STRIDE_POST_MAX_S=2
    stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" "$_step" "$_notice" < /dev/null > /dev/null 2>&1
    STRIDE_POST_MAX_S=2
    STRIDE_ACTIVITY_SPENT_MS=$(( STRIDE_ACTIVITY_SPENT_MS + STRIDE_POST_MS ))
    [ $(( 2000 - STRIDE_ACTIVITY_SPENT_MS )) -lt 1000 ] && STRIDE_ACTIVITY_DOWN=1
  fi
  return 0
}

# (W3280) The gates every step post passes, in stride_step_post's order: a
# .stride.md, no env opt-out, no post earlier in this hook run that got no
# answer or used up the 2-second budget, an env cache with numeric task and claim ids that match $1 and $2 when
# given, a pair no 409 stopped and (unless $3 is `review`) no completion
# recorded, no file opt-out, and an auth file with a usable URL and token. On
# success it sets STRIDE_GATE_TID and STRIDE_GATE_CID and returns 0. The token
# is read only to see that one exists.
stride_step_gate() {
  local _want="$1" _want_cid="${2:-}" _review="${3:-}"
  local _dir="$PROJECT_DIR/.stride" _out _rest _tid="" _cid="" _seen _f _files
  STRIDE_GATE_TID=""
  STRIDE_GATE_CID=""
  [ -f "$STRIDE_MD" ] || return 1
  stride_dir_ok || return 1
  stride_live_reporting_env_off && return 1
  [ "${STRIDE_ACTIVITY_DOWN:-0}" = "1" ] && return 1
  [ -f "$ENV_CACHE" ] || return 1
  _out=$(stride_heartbeat_read_cache) || return 1
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid" in '' | *[!0-9]*) return 1 ;; esac
  case "$_cid" in '' | *[!0-9]*) return 1 ;; esac
  [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ] || return 1
  [ -z "$_want" ] || [ "$_want" = "$_tid" ] || return 1
  [ -z "$_want_cid" ] || [ "$_want_cid" = "$_cid" ] || return 1
  _files=".heartbeat-stopped .heartbeat-completed"
  [ -n "$_review" ] && _files=".heartbeat-stopped"
  for _f in $_files; do
    if [ -f "$_dir/$_f" ]; then
      _seen=""
      { IFS= read -r _seen < "$_dir/$_f"; } 2>/dev/null || :
      [ "$_seen" = "$_tid:$_cid" ] && return 1
    fi
  done
  stride_live_reporting_file_off && return 1
  [ -n "$(stride_heartbeat_auth_url)" ] || return 1
  [ -n "$(stride_heartbeat_auth_token)" ] || return 1
  STRIDE_GATE_TID=$_tid
  STRIDE_GATE_CID=$_cid
  return 0
}

# (W3273) After a successful claim: {step: claim, state: finished}, posted in
# the background. $1 is the task id and $2 the claim id this claim's own
# response proved; the env cache must already name the same pair. Sent markers
# left by any other task:claim pair are removed first, so at most two exist.
# (W3274) So are the dispatch stamps of any other pair: a subagent that failed
# never fires PostToolUse, and its stamp would otherwise stay.
stride_step_post_claim() {
  local _dir="$PROJECT_DIR/.stride" _m
  stride_dir_ok || return 0
  case "$1:$2" in *[!0-9:]* | :* | *:) return 0 ;; esac
  # (W3280) And the hook outcome attempt files of any other pair, so a new
  # claim counts its attempts from 1 again. (W3378) And its waiting records.
  for _m in "$_dir"/.step-sent.* "$_dir"/.agent-step.* "$_dir"/.hook-attempt.* "$_dir"/.user-wait*; do
    [ -e "$_m" ] || [ -L "$_m" ] || continue
    case "$_m" in
      "$_dir/.step-sent.$1.$2."* | "$_dir/.agent-step.$1.$2."* | "$_dir/.hook-attempt.$1.$2."*) : ;;
      "$_dir/.user-wait.$1.$2."* | "$_dir/.user-wait-on.$1.$2" | "$_dir/.user-wait-lock.$1.$2" | "$_dir/.user-wait-refused.$1.$2") : ;;
      *) rm -f "$_m" 2>/dev/null ;;
    esac
  done
  stride_step_post "$1" claim '{"step":"claim","state":"finished"}' bg "$2"
}

# (W3273) Just before a completion goes out, once after_doing has passed:
# {step: complete, state: started} and the skipped events from payload file $2,
# in one request, in the foreground so it reaches the server while the claim is
# still held (a no-review task is Done once the call succeeds, and a post after
# it would be answered 409 claim_released). $1 is the numeric task id in the
# completion URL, or empty when the URL carries none.
stride_step_post_complete() {
  local _events='{"step":"complete","state":"started"}' _skipped
  # A completion URL with no numeric task id (an identifier or a variable)
  # cannot be matched to the cached claim, so it sends nothing.
  case "${1:-}" in '' | *[!0-9]*) return 0 ;; esac
  _skipped=$(stride_step_skipped_events "${2:-}")
  [ -n "$_skipped" ] && _events="$_events,$_skipped"
  stride_step_post "${1:-}" complete "$_events" fg
}

# --- (W3280) Hook outcomes ---------------------------------------------------
# While the claim is held, the after_doing section and (on a needs_review
# completion) the before_review section report what they did, one event per
# request: {step, state: started, attempt} before the first command,
# {state: finished, attempt, duration_ms} when every command passed, and
# {state: failed, attempt, duration_ms[, reason_code: timed_out],
# failed_command} on the command that failed or ran out of budget, posted before
# the hook returns its failure. Every post is in the foreground, and the
# foreground posts of one hook run share one 2-second budget: the first one
# that gets no answer, or that leaves less than a second of it, stops the rest
# for this hook run (STRIDE_ACTIVITY_DOWN). Never stdout, stderr or any output:
# the command line only, cut to at most 200 code points at a word boundary.
# Nothing here can change the hook's exit code, output or result JSON.

# A duration as the server takes it: a whole number from 0 to 2147483647.
stride_hook_outcome_ms() {
  local _v="${1:-0}"
  case "$_v" in '' | *[!0-9]*) _v=0 ;; esac
  _v=${_v#"${_v%%[!0]*}"}
  [ -n "$_v" ] || _v=0
  if [ "${#_v}" -gt 10 ] || [ "$_v" -gt 2147483647 ]; then
    _v=2147483647
  fi
  printf '%s' "$_v"
}

# One outcome event: step $1, state $2 (started, finished or failed), attempt
# $3, and for a finished or failed one the duration $4; a failed one also takes
# $5 (true when the budget ran out) and the command $6. Keys in a fixed order:
# step, state, attempt, duration_ms, reason_code, failed_command. The command
# reaches jq on stdin, never its argv, and jq cuts it and escapes it, the canon
# the PowerShell twin writes by hand. A command over 200 code points keeps its
# first 200 back to the end of the last whole word in them (a word being a
# run with no space, tab, CR or LF), so a token straddling the cut is dropped
# whole rather than sent in part, where the server's redaction could no longer
# recognise it; with no whole word left, failed_command is left out. Without
# jq the command is left out rather than escaped by hand, so a jq-less host
# sends a failed outcome with no failed_command.
stride_hook_outcome_event() {
  local _step="$1" _state="$2" _attempt="$3" _dur="${4:-0}" _timed="${5:-}" _cmd="${6-}" _ev _fc=""
  _ev="{\"step\":\"$_step\",\"state\":\"$_state\",\"attempt\":$_attempt"
  if [ "$_state" != "started" ]; then
    _ev="$_ev,\"duration_ms\":$(stride_hook_outcome_ms "$_dur")"
  fi
  if [ "$_state" = "failed" ]; then
    [ "$_timed" = "true" ] && _ev="$_ev,\"reason_code\":\"timed_out\""
    if [ -n "$_cmd" ] && { [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1; }; then
      _fc=$(printf '%s' "$_cmd" | jq -Rsc "$STRIDE_JQ_WORD_CUT word_cut" 2>/dev/null) || _fc=""
    fi
    [ "$_fc" = '""' ] && _fc=""
    [ -n "$_fc" ] && _ev="$_ev,\"failed_command\":$_fc"
  fi
  printf '%s}' "$_ev"
}

# The next attempt number for hook $3 of task $1, claim $2: the first n from 1
# whose .stride/.hook-attempt.<task>.<claim>.<hook>.<n> this call creates.
# A name that already exists in any form (a file, a link, even a dangling one,
# a FIFO) is skipped without being opened, and noclobber refuses to write over
# a regular file another run created between that check and the create, so two
# runs racing get different numbers. A name that cannot be created and does not
# exist means .stride/ is unusable: no number, so nothing is posted.
stride_hook_attempt_next() {
  local _dir="$PROJECT_DIR/.stride" _n=1 _f
  stride_dir_make || return 1
  while [ "$_n" -le 999 ]; do
    _f="$_dir/.hook-attempt.$1.$2.$3.$_n"
    if [ -e "$_f" ] || [ -L "$_f" ]; then
      _n=$((_n + 1))
      continue
    fi
    if ( set -C; : > "$_f" ) 2>/dev/null; then
      printf '%s' "$_n"
      return 0
    fi
    [ -e "$_f" ] || [ -L "$_f" ] || return 1
    _n=$((_n + 1))
  done
  return 1
}

# Before section $1's first command: decides whether this run reports, takes
# the attempt number and posts started. after_doing reports on the PreToolUse
# of a completion whose URL names the cached task, as complete started does;
# before_review on the PostToolUse of a completion that left the task held for
# review. Any other hook, route or task posts nothing.
stride_hook_outcome_start() {
  local _section="$1" _want="" _review="" _attempt
  STRIDE_OUTCOME_STEP=""
  STRIDE_OUTCOME_ATTEMPT=""
  STRIDE_OUTCOME_REVIEW=""
  [ "${HOOK_NAME:-}" = "$_section" ] || return 0
  [ "${STRIDE_ROUTE_ENDPOINT:-}" = "complete" ] || return 0
  case "${PHASE:-}:$_section" in
    pre:after_doing) _want="${STRIDE_ROUTE_TASK_ID:-}" ;;
    post:before_review) _want="${STRIDE_REVIEW_HELD_TID:-}"; _review=review ;;
    *) return 0 ;;
  esac
  case "$_want" in '' | *[!0-9]*) return 0 ;; esac
  stride_step_gate "$_want" "" "$_review" || return 0
  _attempt=$(stride_hook_attempt_next "$STRIDE_GATE_TID" "$STRIDE_GATE_CID" "$_section") || return 0
  STRIDE_OUTCOME_STEP=$_section
  STRIDE_OUTCOME_TID=$STRIDE_GATE_TID
  STRIDE_OUTCOME_CID=$STRIDE_GATE_CID
  STRIDE_OUTCOME_ATTEMPT=$_attempt
  STRIDE_OUTCOME_REVIEW=$_review
  stride_step_post "$STRIDE_OUTCOME_TID" "$_section" \
    "$(stride_hook_outcome_event "$_section" started "$_attempt")" fg "$STRIDE_OUTCOME_CID" - "$_review"
}

# After section $1 ended: finished with duration $2, or, given a third
# argument, failed with duration $2, the budget flag $3 and the command $4.
# Only the run stride_hook_outcome_start began reports, once.
stride_hook_outcome_end() {
  local _section="$1" _dur="$2" _state=finished _ev
  [ -n "$STRIDE_OUTCOME_ATTEMPT" ] && [ "$STRIDE_OUTCOME_STEP" = "$_section" ] || return 0
  if [ "$#" -ge 3 ]; then
    _state=failed
    _ev=$(stride_hook_outcome_event "$_section" failed "$STRIDE_OUTCOME_ATTEMPT" "$_dur" "$3" "${4-}")
  else
    _ev=$(stride_hook_outcome_event "$_section" finished "$STRIDE_OUTCOME_ATTEMPT" "$_dur")
  fi
  STRIDE_OUTCOME_STEP=""
  stride_step_post "$STRIDE_OUTCOME_TID" "$_section" "$_ev" fg "$STRIDE_OUTCOME_CID" - "$STRIDE_OUTCOME_REVIEW"
}

# --- (W3274) Explorer, planner and reviewer step events ----------------------
# hooks.json runs `agent-step` before and `agent-step-post` after every Agent
# tool call. While a task is claimed, a dispatch of stride:task-explorer, of the
# generic Plan subagent (the planner, stride-workflow Step 3) or of
# stride:task-reviewer posts {step, state: started} before it runs and
# {state: finished, duration_ms} after it returns. Any other subagent type, or
# a dispatch with no claimed task, posts nothing.
#
# This path and the waiting signal below are the only ones above the Bash path
# that read stdin. The Agent tool input carries the prompt and description,
# which can hold task text and tokens. jq reads stdin itself and prints only tool_input.subagent_type and the
# top-level tool_use_id, each checked against a charset inside jq; nothing else
# ever reaches a shell variable, a file or a request. tool_use_id is only a
# local file key: it is never sent. Without jq the path posts nothing.

# The step a subagent type reports, or failure (1) for any other type: exact,
# case-sensitive matches only.
stride_agent_step_name() {
  case "${1:-}" in
    stride:task-explorer) printf 'explorer' ;;
    Plan) printf 'planner' ;;
    stride:task-reviewer) printf 'reviewer' ;;
    *) return 1 ;;
  esac
}

# One agent step event: step $1, state $2 (started or finished), and $3, the
# duration in ms, only when given. Keys in a fixed order; the PowerShell twin
# writes the same bytes.
stride_agent_step_events() {
  local _ev="{\"step\":\"$1\",\"state\":\"$2\""
  [ -n "${3:-}" ] && _ev="$_ev,\"duration_ms\":$3"
  printf '%s}' "$_ev"
}

# Prints `<subagent_type>/<tool_use_id>` from the hook input on stdin, each
# empty unless it is a string in its charset. Reads stdin with jq only.
stride_agent_step_input() {
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    def ok($re): if type == "string" and test($re) then . else "" end;
    if type == "object" then
      ((if (.tool_input | type) == "object" then .tool_input.subagent_type else null end)
        | ok("^[A-Za-z0-9:_.-]{1,64}$"))
      + "/" + (.tool_use_id | ok("^[A-Za-z0-9_-]{1,64}$"))
    else empty end' 2>/dev/null | head -n 1
  return 0
}

# $1 is pre or post. Every cheap gate runs before stdin is read, so with no
# claimed task the hook input is never parsed and no stamp is written;
# stride_step_post then applies all of its own gates again. Never fails.
stride_agent_step_main() {
  local _mode="$1" _dir="$PROJECT_DIR/.stride" _out _rest _tid _cid _f _seen
  local _in _type _key _step _stamp _taken _start="" _now _dur="" _mark
  [ -f "$STRIDE_MD" ] || return 0
  stride_dir_ok || return 0
  stride_live_reporting_env_off && return 0
  [ -f "$ENV_CACHE" ] || return 0
  _out=$(stride_heartbeat_read_cache) || return 0
  _tid=${_out%%$'\n'*}
  _rest=${_out#*$'\n'}
  _cid=${_rest%%$'\n'*}
  case "$_tid" in '' | *[!0-9]*) return 0 ;; esac
  case "$_cid" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ] || return 0
  for _f in .heartbeat-stopped .heartbeat-completed; do
    if [ -f "$_dir/$_f" ]; then
      _seen=""
      { IFS= read -r _seen < "$_dir/$_f"; } 2>/dev/null || :
      [ "$_seen" = "$_tid:$_cid" ] && return 0
    fi
  done
  stride_live_reporting_file_off && return 0
  [ -t 0 ] && return 0
  _in=$(stride_agent_step_input)
  case "$_in" in */*) : ;; *) return 0 ;; esac
  _type=${_in%%/*}
  _key=${_in#*/}
  _step=$(stride_agent_step_name "$_type") || return 0
  [ -n "$_key" ] || _key=_
  _stamp="$_dir/.agent-step.$_tid.$_cid.$_step.$_key"
  if [ "$_mode" = "pre" ]; then
    # The start stamp, written before the post: the finished event's duration
    # is measured from it. Without a tool_use_id the last start wins and no
    # sent marker is made, as two such dispatches cannot be told apart.
    _now=$(now_ms)
    case "$_now" in '' | *[!0-9]*) : ;; *) stride_heartbeat_stamp "$_stamp" "$_now" || : ;; esac
    _mark="$_step-s-$_key"
    [ "$_key" = "_" ] && _mark="-"
    stride_step_post "$_tid" "$_step" "$(stride_agent_step_events "$_step" started)" bg "$_cid" "$_mark"
    return 0
  fi
  # Take the stamp with a rename, so of two racing posts only one reads it.
  _taken="$_stamp.taken.$$"
  if [ -f "$_stamp" ] && [ ! -L "$_stamp" ] && [ ! -e "$_taken" ] && [ ! -L "$_taken" ] \
     && mv -f "$_stamp" "$_taken" 2>/dev/null; then
    { IFS= read -r _start < "$_taken"; } 2>/dev/null || _start=""
    rm -f "$_taken" 2>/dev/null
  fi
  _start=${_start%$'\r'}
  case "$_start" in
    '' | *[!0-9]*) _start="" ;;
    *) [ "${#_start}" -le 15 ] || _start="" ;;
  esac
  if [ -n "$_start" ]; then
    _now=$(now_ms)
    case "$_now" in
      '' | *[!0-9]*) : ;;
      *)
        # The server takes 0..2147483647: a clock step back reads 0.
        _dur=$(( _now - 10#$_start ))
        [ "$_dur" -lt 0 ] && _dur=0
        [ "$_dur" -gt 2147483647 ] && _dur=2147483647
        ;;
    esac
  fi
  # No start stamp (a lost PreToolUse): finished with no duration, so the
  # step still shows as done rather than not reached.
  _mark="$_step-f-$_key"
  [ "$_key" = "_" ] && _mark="-"
  stride_step_post "$_tid" "$_step" "$(stride_agent_step_events "$_step" finished "$_dur")" bg "$_cid" "$_mark"
  return 0
}

# $1, optional, is the hook section running now. Only run_stride_section passes
# it, in-process; the `heartbeat` phases pass none, so an inherited HOOK_NAME
# can never name an activity.
stride_heartbeat_main() {
  local _dir="$PROJECT_DIR/.stride" _stamp _sstamp _now _out="" _rest _tid="" _cid="" _agent=""
  local _stopped="" _done="" _url _tok _body _key _activity="" _claimed=false
  [ -f "$STRIDE_MD" ] || return 0
  stride_live_reporting_env_off && return 0
  _stamp="$_dir/.heartbeat-last"
  _sstamp="$_dir/.session-signal-last"
  _now=$(date +%s 2>/dev/null)
  case "$_now" in
    '' | *[!0-9]*) return 0 ;;
  esac
  # Neither post is due: exit before reading anything else.
  stride_heartbeat_due "$_stamp" "$_now" || stride_heartbeat_due "$_sstamp" "$_now" || return 0

  if [ -f "$ENV_CACHE" ]; then
    _out=$(stride_heartbeat_read_cache) || _out=""
    _tid=${_out%%$'\n'*}
    _rest=${_out#*$'\n'}
    _cid=${_rest%%$'\n'*}
    _agent=${_rest#*$'\n'}
    _agent=${_agent%%$'\n'*}
  fi
  # (W3261) The no-claim rule: a claim is held only while the cache names a
  # numeric task:claim pair that no 409 stopped and no successful completion
  # recorded in .stride/.heartbeat-completed.
  case "$_tid:$_cid" in
    *[!0-9:]* | :* | *:) : ;;
    *)
      if [ "${#_tid}" -le 18 ] && [ "${#_cid}" -le 18 ]; then
        _claimed=true
        if [ -f "$_dir/.heartbeat-stopped" ]; then
          { IFS= read -r _stopped < "$_dir/.heartbeat-stopped"; } 2>/dev/null || :
          [ "$_stopped" = "$_tid:$_cid" ] && _claimed=false
        fi
        if [ -f "$_dir/.heartbeat-completed" ]; then
          { IFS= read -r _done < "$_dir/.heartbeat-completed"; } 2>/dev/null || :
          [ "$_done" = "$_tid:$_cid" ] && _claimed=false
        fi
      fi
      ;;
  esac

  if [ "$_claimed" = "true" ]; then
    stride_heartbeat_due "$_stamp" "$_now" || return 0
    stride_live_reporting_file_off && return 0
    _url=$(stride_heartbeat_auth_url)
    _tok=$(stride_heartbeat_auth_token)
    [ -n "$_url" ] && [ -n "$_tok" ] || return 0
    # Stamp BEFORE sending, and send nothing when the stamp cannot be written:
    # an unwritable .stride/ must not turn into a post on every tool call.
    stride_heartbeat_stamp "$_stamp" "$_now" || return 0
    _body=$(stride_heartbeat_body "$_cid" "$_agent" "$(stride_plugin_version)")
    # Every fd redirected: a child holding the caller's stdout would make Claude
    # Code (or a test's $(...)) wait for the post after all.
    ( stride_heartbeat_send "$_tid" "$_cid" "$_body" "$_url" "$_tok" ) < /dev/null > /dev/null 2>&1 &
    return 0
  fi

  # (W3261) No claim: the session signal, at most once a minute.
  stride_heartbeat_due "$_sstamp" "$_now" || return 0
  stride_live_reporting_file_off && return 0
  _url=$(stride_heartbeat_auth_url)
  _tok=$(stride_heartbeat_auth_token)
  [ -n "$_url" ] && [ -n "$_tok" ] || return 0
  _key=$(stride_session_key)
  [ -n "$_key" ] || return 0
  case "${1:-}" in
    after_review | after_goal) _activity="$1" ;;
  esac
  stride_heartbeat_stamp "$_sstamp" "$_now" || return 0
  _body=$(stride_session_signal_body "$_key" "$_agent" "$_activity" "$(stride_plugin_version)")
  ( stride_session_signal_send "$_body" "$_url" "$_tok" ) < /dev/null > /dev/null 2>&1 &
  return 0
}

# (W3189) hooks.json runs `heartbeat-post` on PostToolUse and `heartbeat` on
# PreToolUse: neither reads stdin for this (only a turn's wait does, below), so
# the argument is the only way it can know which event fired, and only PostToolUse delivers a stop notice.
if [ "$PHASE" = "heartbeat-post" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_heartbeat_deliver_notice
  stride_heartbeat_main
  exit 0
fi
if [ "$PHASE" = "heartbeat" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_heartbeat_main
  # (W3405) A tool call of the main session ends the wait of a turn that had
  # ended. Only while there is one: go on to the waiting signal's dispatch.
  _turn_on=""
  for _turn_f in "$PROJECT_DIR"/.stride/.user-wait.*.turn; do
    [ -e "$_turn_f" ] && _turn_on=1
  done
  [ -n "$_turn_on" ] || exit 0
fi
# (W3274) hooks.json runs `agent-step` on PreToolUse and `agent-step-post` on
# PostToolUse of the Agent tool only. Silent, exit 0, the post in the
# background: it can never block or fail the dispatch it reports. No
# redirection on the call: bash would keep the caller's stdout open in a saved
# descriptor, the background post would inherit it, and Claude Code would wait
# for the post after all. The path writes nothing to stdout or stderr itself.
if [ "$PHASE" = "agent-step" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_step_main pre
  exit 0
fi
if [ "$PHASE" = "agent-step-post" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_agent_step_main post
  exit 0
fi

# --- (W3378) The waiting signal ----------------------------------------------
# hooks.json runs `user-wait` when Claude Code asks the user something
# (PermissionRequest) and `user-wait-end` on the events that mean the asking
# agent went on (docs/waiting-signal.md). While a task is claimed the server is
# told {step: user_wait, state: started, kind} when the first prompt opens and
# {state: finished} when the last one is answered.
#
# A hook only changes small files under .stride/ and starts a background
# worker. T is the task id and C the claim id; every file is one line:
#   .user-wait.T.C.<agent>   permission or question: that agent has a prompt
#                            open. <agent> is main or sub-<agent_id>.
#   .user-wait-on.T.C        the kind the server was told; no file, no wait
#   .user-wait-lock.T.C      held by one worker for one compare and one post
#   .user-wait-refused.T.C   an older server refused: no more for this claim
# The worker compares the first two under the lock and posts the difference, so
# an end never goes out before its start, prompts opened together send one
# start, and a prompt opened during an end is put right by its own worker.
#
# Only the event name, whether the tool is AskUserQuestion, the agent id and
# the ids of the background tasks are taken from the hook input, inside jq.
# (W3405) So are their status and whether session_crons is empty.
# Without jq the path sends nothing. It never prints: output here could answer
# the prompt.

# (W3405) A turn that ends while the task is claimed is a question too, whatever
# its text: with nothing of the session still running, only the user can start it
# again. hooks.json runs `user-wait-stop` on Stop, which does what
# `user-wait-end` does and then writes one more record:
#   .user-wait.T.C.turn      <epoch of the Stop> <the Stop gate's counter line>
# It counts as an open question once it is 15 seconds old, so a Stop that is
# refused and gone on from is never shown. Ending it is deleting it: there is no
# pending state to change over and so no race with an end. The counter line is
# how the hook sees the gate's decision, which runs beside it: the gate writes a
# new line when it refuses, and a record made before that never counts.
# The main session's next prompt or tool call and the end of the session delete
# it, and so does a Stop with something running.

# The first line of $1, or nothing when it is not a plain file.
stride_user_wait_read() {
  local _l=""
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    { IFS= read -r _l < "$1"; } 2>/dev/null || :
  fi
  printf '%s' "${_l%$'\r'}"
}

# How long a turn must have ended before it counts as a wait, in seconds.
# STRIDE_TURN_WAIT_SECS can only shorten it, for tests.
stride_turn_wait_secs() {
  case "${STRIDE_TURN_WAIT_SECS:-}" in
    [1-9] | 1[0-5]) printf '%s' "$STRIDE_TURN_WAIT_SECS" ;;
    *) printf '15' ;;
  esac
}

# True when turn record $1 counts: it is old enough, and the gate has refused
# nothing since. The gate deletes its line when it permits, so no line is no
# refusal.
stride_turn_wait_counts() {
  local _l _at _gate _now
  _l=$(stride_user_wait_read "$1")
  case "$_l" in [1-9]*' '*) : ;; *) return 1 ;; esac
  _at=${_l%% *}
  case "$_at" in *[!0-9]*) return 1 ;; esac
  [ "${#_at}" -le 12 ] || return 1
  _now=$(date +%s 2>/dev/null)
  case "$_now" in '' | *[!0-9]*) return 1 ;; esac
  [ "$((_now - _at))" -ge "$(stride_turn_wait_secs)" ] || return 1
  _gate=$(stride_user_wait_read "$PROJECT_DIR/.stride/.stop-gate-blocks")
  [ -z "$_gate" ] || [ "$_gate" = "${_l#* }" ]
}

# What the open records under prefix $1 add up to: question when any agent asks
# one, else permission, or nothing when no prompt is open. A name with a dot
# after the prefix is a temp file still being written.
stride_user_wait_kind() {
  local _f _a _want=""
  for _f in "$1"*; do
    _a=${_f#"$1"}
    case "$_a" in
      *.*) continue ;;
      turn)
        if stride_turn_wait_counts "$_f"; then _want=question; fi
        continue
        ;;
      main | sub-*) : ;;
      *) continue ;;
    esac
    case "$(stride_user_wait_read "$_f")" in
      question) _want=question ;;
      permission) [ -n "$_want" ] || _want=permission ;;
    esac
  done
  printf '%s' "$_want"
}

# Takes lock file $1 with owner token $2, waiting up to 30 seconds. A holder
# makes one post of at most 2 seconds, so an owner unchanged for 5 is dead.
stride_user_wait_lock() {
  local _seen _prev="" _same=0 _i=0
  while [ "$_i" -lt 150 ]; do
    if [ ! -L "$1" ] && ( set -C; printf '%s\n' "$2" > "$1" ) 2>/dev/null; then return 0; fi
    _seen=$(stride_user_wait_read "$1")
    if [ "$_seen" = "$_prev" ]; then
      _same=$((_same + 1))
    else
      _prev=$_seen
      _same=0
    fi
    if [ "$_same" -ge 25 ]; then
      rm -f "$1" 2>/dev/null || return 1
      _same=0
    fi
    sleep 0.2
    _i=$((_i + 1))
  done
  return 1
}

# The worker, always in the background: task $1, claim $2, after $3 seconds.
stride_user_wait_sync() {
  local _d="$PROJECT_DIR/.stride" _me="$$.$RANDOM" _p _on _lock _refused _want _was _ev
  _p="$_d/.user-wait.$1.$2."
  _on="$_d/.user-wait-on.$1.$2"
  _lock="$_d/.user-wait-lock.$1.$2"
  _refused="$_d/.user-wait-refused.$1.$2"
  [ "$3" = "0" ] || sleep "$3"
  stride_user_wait_lock "$_lock" "$_me" || return 0
  _want=$(stride_user_wait_kind "$_p")
  _was=$(stride_user_wait_read "$_on")
  if [ "$_want" != "$_was" ] && [ ! -e "$_refused" ]; then
    _ev='{"step":"user_wait","state":"finished"}'
    [ -z "$_want" ] || _ev="{\"step\":\"user_wait\",\"state\":\"started\",\"kind\":\"$_want\"}"
    # A start is noted before it goes out: one that got no answer may still
    # have arrived, so its end must be sent too.
    if [ -z "$_want" ] || stride_heartbeat_stamp "$_on" "$_want"; then
      STRIDE_POST_CODE=""
      # In the foreground of this background worker: the lock covers the post.
      stride_step_post "$1" user_wait "$_ev" fg "$2" -
      case "$STRIDE_POST_CODE" in
        404 | 422)
          # A server that does not know the signal. The heartbeats go on.
          stride_heartbeat_stamp "$_refused" 1 || :
          rm -f "$_p"* "$_on" 2>/dev/null
          ;;
        # No answer: an end is tried again at the next ending event.
        '' | 000 | 429 | 5[0-9][0-9]) : ;;
        *) [ -n "$_want" ] || rm -f "$_on" 2>/dev/null ;;
      esac
    fi
  fi
  [ "$(stride_user_wait_read "$_lock")" = "$_me" ] && rm -f "$_lock" 2>/dev/null
  return 0
}

# Prints `<event>/<kind>/<agent>/<idle>/<ids>` from the hook input on stdin.
# <agent> is empty for an agent_id outside its charset; <ids> is the background
# tasks' ids between spaces, or - when the input has no such list. <idle> is
# idle when that list is there, none of its tasks runs (one with no status
# counts as running) and no prompt is scheduled, else -. \z, not $: jq's $ also
# matches before a trailing newline.
stride_user_wait_input() {
  [ "${HAS_JQ:-false}" = "true" ] || command -v jq > /dev/null 2>&1 || return 0
  jq -r '
    def ok($re): if type == "string" and test($re) then . else "" end;
    if type == "object" then
      (.hook_event_name | ok("^[A-Za-z]{1,32}\\z"))
      + "/" + (if .tool_name == "AskUserQuestion" then "question" else "permission" end)
      + "/" + (if .agent_id == null then "main"
               else (.agent_id | ok("^[A-Za-z0-9_-]{1,64}\\z") | if . == "" then "" else "sub-" + . end) end)
      + "/" + (if (.background_tasks | type) == "array"
                  and ([.background_tasks[] | type == "object" and (.status | type) == "string" and .status != "running"] | all)
                  and (.session_crons == null or .session_crons == [])
               then "idle" else "-" end)
      + "/" + (if (.background_tasks | type) == "array"
               then " " + ([.background_tasks[] | objects | .id | ok("^[A-Za-z0-9_-]{1,64}\\z") | select(. != "")] | join(" ")) + " "
               else "-" end)
    else empty end' 2>/dev/null | head -n 1
  return 0
}

# $1 is start, end, stop (an end that can also start a turn's wait) or resume
# (a tool call, which ends a turn's wait and nothing else). Never fails.
stride_user_wait_main() {
  local _d="$PROJECT_DIR/.stride" _f _any="" _t _c _p _on _in _ev _kind _agent _idle _ids _gone="" _at="" _gate=""
  stride_dir_ok || return 0
  if [ "$1" = "stop" ]; then
    # First of all: the gate runs beside this hook and may refuse at any moment.
    _gate=$(stride_user_wait_read "$_d/.stop-gate-blocks")
    _at=$(date +%s 2>/dev/null)
  fi
  if [ "$1" = "end" ]; then
    # Nothing open, the usual case: leave before the input or the cache is read.
    for _f in "$_d"/.user-wait.* "$_d"/.user-wait-on.*; do
      if [ -e "$_f" ]; then _any=1; break; fi
    done
    [ -n "$_any" ] || return 0
  fi
  if ! stride_step_gate ""; then
    # The claim ended or reporting is off: forget the wait, send nothing.
    [ "$1" != "start" ] && rm -f "$_d"/.user-wait.* "$_d"/.user-wait-on.* 2>/dev/null
    return 0
  fi
  _t=$STRIDE_GATE_TID
  _c=$STRIDE_GATE_CID
  _p="$_d/.user-wait.$_t.$_c."
  _on="$_d/.user-wait-on.$_t.$_c"
  [ "$1" = "start" ] && [ -e "$_d/.user-wait-refused.$_t.$_c" ] && return 0
  [ -t 0 ] && return 0
  _in=$(stride_user_wait_input)
  case "$_in" in */*/*/*/*) : ;; *) return 0 ;; esac
  _ev=${_in%%/*}; _in=${_in#*/}
  _kind=${_in%%/*}; _in=${_in#*/}
  _agent=${_in%%/*}; _in=${_in#*/}
  _idle=${_in%%/*}; _ids=${_in#*/}
  [ -n "$_agent" ] || return 0
  if [ "$1" = "start" ]; then
    [ "$_ev" = "PermissionRequest" ] || return 0
    stride_heartbeat_stamp "$_p$_agent" "$_kind" || return 0
    # A second later, so a prompt that another hook answers at once is not shown.
    ( stride_user_wait_sync "$_t" "$_c" 1 ) < /dev/null > /dev/null 2>&1 &
    return 0
  fi
  if [ "$1" = "resume" ]; then
    [ "$_ev:$_agent" = "PreToolUse:main" ] || return 0
    rm -f "${_p}turn" 2>/dev/null
    ( stride_user_wait_sync "$_t" "$_c" 0 ) < /dev/null > /dev/null 2>&1 &
    return 0
  fi
  case "$_ev:$_agent" in
    PostToolBatch:main | Interrupt:main | UserPromptSubmit:main)
      [ -e "${_p}turn" ] && rm -f "${_p}turn" 2>/dev/null && _gone=1
      ;;
  esac
  case "$_ev:$_agent" in
    SessionEnd:*)
      for _f in "$_p"*; do
        [ -e "$_f" ] && rm -f "$_f" 2>/dev/null && _gone=1
      done
      ;;
    SubagentStop:main) return 0 ;;
    PostToolBatch:* | SubagentStop:* | Interrupt:* | UserPromptSubmit:* | Stop:*)
      [ -e "$_p$_agent" ] && rm -f "$_p$_agent" 2>/dev/null && _gone=1
      ;;
    *) return 0 ;;
  esac
  # A subagent stopped while it waited sends nothing of its own, but the main
  # session's next Stop no longer lists it.
  if [ "$_ev:$_agent" = "Stop:main" ] && [ "$_ids" != "-" ]; then
    for _f in "$_p"sub-*; do
      [ -e "$_f" ] || continue
      # A dot after the prefix: a record another hook is still writing.
      case "${_f#"$_p"}" in *.*) continue ;; esac
      case "$_ids" in
        *" ${_f#"$_p"sub-} "*) : ;;
        *) rm -f "$_f" 2>/dev/null && _gone=1 ;;
      esac
    done
  fi
  if [ "$1:$_ev:$_agent" = "stop:Stop:main" ]; then
    if [ "$_idle" != "idle" ] || [ -e "$_d/.user-wait-refused.$_t.$_c" ]; then
      [ -e "${_p}turn" ] && rm -f "${_p}turn" 2>/dev/null && _gone=1
    # One that counts already is the same wait: it keeps its start.
    elif ! stride_turn_wait_counts "${_p}turn" && stride_heartbeat_stamp "${_p}turn" "$_at $_gate"; then
      # The hook is long gone when this one wakes.
      ( trap '' HUP; stride_user_wait_sync "$_t" "$_c" "$(stride_turn_wait_secs)" ) < /dev/null > /dev/null 2>&1 &
    fi
  fi
  # A record went away, or an earlier end got no answer.
  if [ -n "$_gone" ] || { [ -e "$_on" ] && [ -z "$(stride_user_wait_kind "$_p")" ]; }; then
    ( stride_user_wait_sync "$_t" "$_c" 0 ) < /dev/null > /dev/null 2>&1 &
  fi
  return 0
}

# Silent, exit 0, the post in the background, and no redirection on the call,
# all for the reasons given at the agent-step dispatch above.
if [ "$PHASE" = "user-wait" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_user_wait_main start
  exit 0
fi
if [ "$PHASE" = "user-wait-end" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_user_wait_main end
  exit 0
fi
if [ "$PHASE" = "user-wait-stop" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_user_wait_main stop
  exit 0
fi
# (W3405) The heartbeat dispatch above comes here only when a turn's wait is on.
if [ "$PHASE" = "heartbeat" ] && [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  stride_user_wait_main resume
  exit 0
fi

# --- Per-file diff capture (G148/W719 contract, Option D semantic) ---
# Emits a JSON array of `{path, diff}` entries to stdout, one per file that
# differs between $1 (base ref) and the agent's WORKING TREE at the time the
# function runs. The snapshot captures committed-since-base, staged-but-
# uncommitted, modified-but-unstaged, AND untracked-but-not-gitignored changes
# in a single pass — so reviewers see the agent's full working state at
# completion time, regardless of whether the agent committed before calling
# /complete. Truncates diffs over 500 lines with the contract marker; emits
# the binary placeholder for files git reports as binary in --numstat (tracked)
# or that contain a NUL byte (untracked). Falls back to HEAD~1 when the
# provided base is empty or unresolvable. Returns an empty array (and exit 0)
# for any degraded path (jq missing, git missing, not in a repo, no commits to
# diff) so callers can treat this strictly as "best-effort capture".
# (D236) Run a git subcommand once per attributed range and concatenate the
# output. Extracted because the same loop appeared at four call sites in
# capture_changed_files, differing only in the git subcommand — and a
# range-expansion bug fixed at three of four sites is exactly the class of
# defect this file has already paid for.
#   $1  newline-separated "<from> <to>" ranges (the sentinel is skipped)
#   $2  pathspec to limit to, or "" for none
#   $3+ git arguments
# Invocation order matters and is why the pathspec is its own parameter rather
# than part of "$@": git wants `diff <from> <to> -- <path>`, and everything
# after `--` is a path — passing the pathspec inside the argument list put it
# BEFORE the endpoints and silently produced an empty per-file patch.
expand_own_ranges() {
  local _ranges="$1" _path="$2"; shift 2
  local _r _rf _rt
  local _no_auth=':(exclude,top,icase,glob)**/.stride_auth.md'
  while IFS= read -r _r; do
    [ -n "$_r" ] || continue
    [ "$_r" = "$STRIDE_NO_OWN_COMMITS" ] && continue
    _rf="${_r%% *}"; _rt="${_r##* }"
    # (D600) The ends can come from the env cache, and git takes an end that
    # starts with a dash as an option: --output=<file> writes to that file.
    case "$_rf" in -*) continue ;; esac
    case "$_rt" in -*) continue ;; esac
    if [ -n "$_path" ]; then
      git "$@" "$_rf" "$_rt" -- ":(literal)$_path" "$_no_auth" 2>/dev/null || true
    else
      git "$@" "$_rf" "$_rt" 2>/dev/null || true
    fi
  done <<< "$_ranges"
}

capture_changed_files() {
  local base="${1:-}"
  # (D236) Optional: newline-separated "<from> <to>" git ranges naming the
  # commits that belong to THIS task, with any nested task's commits already
  # removed. When empty the function behaves exactly as it always has —
  # `git diff <base>` against the working tree — so every existing caller and
  # test is untouched. When set, the committed half of the snapshot is built
  # from these ranges instead, and the working-tree half is added on top,
  # because uncommitted changes belong to whoever is completing now.
  local own_ranges="${2:-}"
  local max_lines=500
  local trunc_marker="[diff truncated at 500 lines]"
  local bin_placeholder="[binary file — no diff captured]"
  # (D599) git reads the path of a per-file diff as a pattern: "*.md" would
  # match the credentials file, and a file replaced by a folder would match
  # everything in it. So each path is passed as literal text, and the
  # credentials file is excluded from every one of those diffs as well. A
  # submodule shows as its commit only (--submodule=short): a user's
  # diff.submodule=diff would write out the files inside it.
  local no_auth=':(exclude,top,icase,glob)**/.stride_auth.md'

  if ! command -v jq > /dev/null 2>&1 || ! command -v git > /dev/null 2>&1; then
    printf '[]\n'
    return 0
  fi

  if [ -z "$base" ] || ! git rev-parse --verify "$base" > /dev/null 2>&1; then
    if git rev-parse --verify "HEAD~1" > /dev/null 2>&1; then
      base="HEAD~1"
    else
      printf '[]\n'
      return 0
    fi
  fi

  # (D278) Every path listing below uses -z and is read NUL-delimited into a
  # bash array. git quotes any path holding a byte >= 0x80 (also TAB, newline,
  # backslash, double quote) in its non--z output, under core.quotePath, which
  # defaults to true — so a Cyrillic path arrived as the literal 14-character
  # string "\320\264\320\276\320\272/plain.txt". That spelling was written
  # into the snapshot AND fed back to `git diff -- <path>`, which matches
  # nothing because the quoted form is not a valid pathspec: the entry carried
  # a fabricated path AND an empty diff, losing 100% of that file's content.
  # -z emits the raw bytes git accepts as a pathspec, fixing both halves.
  #
  # A scalar `$(...)` capture CANNOT hold a NUL-delimited list — bash drops the
  # NULs and the paths run together into one string. Hence the
  # `while IFS= read -r -d ''` array loops throughout.
  #
  # Arrays are also why the dedupe/exclusion pass below is hand-rolled rather
  # than awk: this hook runs on macOS's BSD awk, which does NOT honour
  # RS="\0" (verified — it stops at the first NUL), so the previous
  # `awk 'NF && !seen[$0]++'` has no NUL-safe equivalent here.
  #
  # Do NOT "fix" this by setting core.quotePath: it is user config the hook
  # must never mutate.

  # Tracked files that differ between base and the working tree (committed,
  # staged, and unstaged changes all surface in a single `git diff <base>`).
  local -a tracked_files=()
  local _cf_tf
  if [ -n "$own_ranges" ]; then
    # Union of every attributed range plus the uncommitted working tree.
    while IFS= read -r -d '' _cf_tf; do
      [ -n "$_cf_tf" ] && tracked_files+=("$_cf_tf")
    done < <( {
      expand_own_ranges "$own_ranges" "" diff --name-only -z
      git diff --name-only -z HEAD 2>/dev/null || true
    } )
  else
    while IFS= read -r -d '' _cf_tf; do
      [ -n "$_cf_tf" ] && tracked_files+=("$_cf_tf")
    done < <(git diff --name-only -z "$base" 2>/dev/null || true)
  fi

  # Untracked files not covered by .gitignore.
  local -a untracked_files=()
  local _cf_uf
  while IFS= read -r -d '' _cf_uf; do
    [ -n "$_cf_uf" ] && untracked_files+=("$_cf_uf")
  done < <(git ls-files --others --exclude-standard -z 2>/dev/null || true)

  # Combine; dedupe by path. Untracked entries should not overlap tracked
  # (git would report a path as one OR the other, not both), but the
  # `_cf_seen` membership check below makes the single-entry-per-path
  # invariant explicit. (D278 replaced the awk `!seen[$0]++` pass this
  # comment used to describe — see the -z note above for why awk cannot do
  # the job on a NUL-delimited list.)
  #
  # Exclude the hook's OWN bookkeeping artifacts (D67): the upload-state file
  # and the on-disk snapshot live at the project/repo root and otherwise pass
  # both nets — .stride-diff-upload-state as an untracked entry, and either of
  # them as a tracked diff once a project's after_doing auto-commit has staged
  # them. git's name-only/ls-files output is repo-root-relative, so the exact
  # whole-line match anchors to the ROOT artifacts only; a same-named file in a
  # subdirectory (e.g. sub/.stride-changed-files.json) has a path prefix and is
  # still captured.
  # (W1457) Also hard-exclude by name: .stride.md (the hook script itself,
  # routinely dirty in working repos), .stride_auth.md (credentials — must
  # NEVER be uploaded, tracked, untracked, or edited, in any folder), and the
  # claim-time
  # dirty-baseline state file (a hook artifact like the two above).
  # (W1609) Hard-exclude the whole root-level .stride/ state directory — it
  # holds hook-internal artifacts (the orchestrator marker, the canonical
  # .last-api-response.json capture) that are gitignored in real projects but
  # must never appear in a task's changed_files even in repos that forgot to
  # ignore them.
  local -a all_files=()
  local _cf_seen=$'\n'
  local _cf_cand
  for _cf_cand in ${tracked_files[@]+"${tracked_files[@]}"} ${untracked_files[@]+"${untracked_files[@]}"}; do
    [ -n "$_cf_cand" ] || continue
    case "$_cf_cand" in
      .stride-diff-upload-state|.stride-changed-files.json|.stride-dirty-baseline|.stride.md) continue ;;
      # (D599) The credentials file at ANY depth, in any letter case: a
      # monorepo can hold one per folder, and macOS and Windows open it
      # whatever its case.
      .[sS][tT][rR][iI][dD][eE]_[aA][uU][tT][hH].[mM][dD] | */.[sS][tT][rR][iI][dD][eE]_[aA][uU][tT][hH].[mM][dD]) continue ;;
      .stride/*) continue ;;
    esac
    # Dedupe. The membership index is a newline-delimited string because bash
    # 3.2 has no associative arrays and no variable can hold a NUL. A path
    # containing a literal newline therefore dedupes imprecisely — the same
    # limit the awk pass had, and the entry is still captured correctly.
    case "$_cf_seen" in
      *$'\n'"$_cf_cand"$'\n'*) continue ;;
    esac
    _cf_seen="${_cf_seen}${_cf_cand}"$'\n'
    all_files+=("$_cf_cand")
  done

  if [ "${#all_files[@]}" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi

  # numstat for tracked changes — used to detect binaries among tracked files
  # via the `- - <path>` marker. Untracked files are not in numstat; their
  # binary detection runs separately on file contents.
  # (D278) Binary detection reads `--numstat -z` and collects the set of binary
  # paths up front. The -z form is not just the non--z form with NULs: for a
  # RENAME git emits THREE NUL tokens — "<added>TAB<deleted>TAB" (no path), then
  # the old path, then the new path — where an ordinary entry is a single
  # "<added>TAB<deleted>TAB<path>" token. The previous fixed-three-field TAB scan
  # could never match a renamed file, so a renamed BINARY escaped the
  # placeholder and leaked a raw "Binary files ... differ" body. This walk
  # advances variably and records the NEW path, which is the one the snapshot
  # lists. (Ported from stride-hook.ps1 Get-NumstatBinarySet.)
  local -a binary_paths=()
  local _cf_ns _cf_ns_added _cf_ns_rest _cf_ns_deleted _cf_ns_path
  local _cf_ns_isbin=0 _cf_ns_state=0
  while IFS= read -r -d '' _cf_ns; do
    case "$_cf_ns_state" in
      1) _cf_ns_state=2; continue ;;
      2) _cf_ns_state=0
         [ "$_cf_ns_isbin" -eq 1 ] && binary_paths+=("$_cf_ns")
         continue ;;
    esac
    _cf_ns_added="${_cf_ns%%	*}"
    _cf_ns_rest="${_cf_ns#*	}"
    _cf_ns_deleted="${_cf_ns_rest%%	*}"
    _cf_ns_path="${_cf_ns_rest#*	}"
    if [ "$_cf_ns_added" = "-" ] && [ "$_cf_ns_deleted" = "-" ]; then
      _cf_ns_isbin=1
    else
      _cf_ns_isbin=0
    fi
    if [ -z "$_cf_ns_path" ]; then
      _cf_ns_state=1
    elif [ "$_cf_ns_isbin" -eq 1 ]; then
      binary_paths+=("$_cf_ns_path")
    fi
  done < <( if [ -n "$own_ranges" ]; then
      expand_own_ranges "$own_ranges" "" diff --numstat -z
      git diff --numstat -z HEAD 2>/dev/null || true
    else
      git diff --numstat -z "$base" 2>/dev/null || true
    fi )

  local jsonl_file
  jsonl_file=$(mktemp)

  # (W1457) Claim-time dirty baseline: paths that were already modified or
  # untracked when the task was claimed are excluded from the snapshot
  # UNLESS the file changed again after claim (blob hash differs). When in
  # doubt — unhashable, deleted-after-claim, hash mismatch — include: one
  # extra diff beats silently losing task work. A missing/empty baseline
  # (older claim, non-git dir) falls back to the unfiltered behavior.
  local _baseline_file="${PROJECT_DIR:-.}/.stride-dirty-baseline"

  # (D142) Paths that differ between base and HEAD are COMMITTED task work —
  # the task's auto-commit contains them, so the baseline filter below must
  # never drop them. D137 silently lost 4 tracked edits and an untracked
  # migration exactly this way: they were dirty at claim time, the auto-commit
  # committed that same content, and the unchanged-since-claim blob hash then
  # excluded them from the snapshot.
  local -a committed_range=()
  local _cf_cr
  while IFS= read -r -d '' _cf_cr; do
    [ -n "$_cf_cr" ] && committed_range+=("$_cf_cr")
  done < <( if [ -n "$own_ranges" ]; then
      expand_own_ranges "$own_ranges" "" diff --name-only -z
    else
      git diff --name-only -z "$base" HEAD 2>/dev/null || true
    fi )

  local file
  for file in ${all_files[@]+"${all_files[@]}"}; do
    [ -z "$file" ] && continue

    if [ -s "$_baseline_file" ]; then
      local _bl _bl_hash _bl_path _cur_hash _bl_excluded=0
      while IFS= read -r _bl; do
        _bl_hash="${_bl%% *}"
        _bl_path="${_bl#* }"
        if [ "$_bl_path" = "$file" ]; then
          if [ -f "$file" ]; then
            _cur_hash=$(git hash-object -- "$file" 2>/dev/null || echo "unhashable-now")
          else
            _cur_hash="absent"
          fi
          if [ "$_cur_hash" = "$_bl_hash" ] && [ "$_bl_hash" != "unhashable" ]; then
            _bl_excluded=1
          fi
          break
        fi
      done < "$_baseline_file"
      # (D142) Committed-range override: a path the task's commits contain is
      # task work by definition — never baseline-excluded.
      if [ "$_bl_excluded" -eq 1 ] && [ "${#committed_range[@]}" -gt 0 ]; then
        local _cr
        for _cr in "${committed_range[@]}"; do
          if [ "$_cr" = "$file" ]; then
            _bl_excluded=0
            break
          fi
        done
      fi
      [ "$_bl_excluded" -eq 1 ] && continue
    fi

    # Determine whether this path is in the untracked list (membership lookup,
    # not just empty check — tracked_files and untracked_files were merged
    # above with dedupe).
    local is_untracked=0
    if [ "${#untracked_files[@]}" -gt 0 ]; then
      local u
      for u in "${untracked_files[@]}"; do
        if [ "$u" = "$file" ]; then
          is_untracked=1
          break
        fi
      done
    fi

    local is_binary=0
    local diff_text=""

    if [ "$is_untracked" -eq 1 ]; then
      # Untracked: synthesize a new-file unified patch by diffing the file
      # against /dev/null. `git diff --no-index` exits 1 when files differ —
      # that is the expected path here, so we ignore the exit code and
      # capture whatever stdout it produced. --no-color guards against
      # pager/color being inherited from the user's git config.
      #
      # Binary detection uses git's own determination: when --no-index sees
      # a binary file, it emits "Binary files /dev/null and <path> differ"
      # instead of a unified patch. Sniffing that prefix is more reliable
      # than a NUL-byte grep (bash truncates $'\0' to an empty pattern,
      # which matches every line and falsely flags text files as binary).
      diff_text=$(git diff --no-index --no-color -- /dev/null "$file" 2>/dev/null)
      # For new files, --no-index emits a header (`diff --git`,
      # `new file mode`, `index ...`) BEFORE the "Binary files ... differ"
      # sentinel line, so we have to check anywhere in the output rather
      # than just the prefix.
      if printf '%s\n' "$diff_text" | grep -q '^Binary files .* differ$'; then
        is_binary=1
      fi
    elif [ "${#binary_paths[@]}" -gt 0 ]; then
      local _bp
      for _bp in "${binary_paths[@]}"; do
        if [ "$_bp" = "$file" ]; then
          is_binary=1
          break
        fi
      done
    fi

    if [ "$is_binary" -eq 1 ]; then
      diff_text="$bin_placeholder"
    else
      if [ "$is_untracked" -eq 0 ]; then
        if [ -n "$own_ranges" ]; then
          # (D236) One patch per attributed range that touched this path, then
          # the uncommitted change on top. A file touched in two runs — the
          # interleaved shape, where the task committed both before and after a
          # nested task's window — legitimately yields two patches; each is a
          # complete unified diff with its own header, and together they are
          # exactly this task's change to the file and nothing else. A file
          # both this task and a nested task touched shows only THIS task's
          # hunks, which is the whole point.
          diff_text=$( {
            expand_own_ranges "$own_ranges" "$file" diff --submodule=short
            git diff --submodule=short HEAD -- ":(literal)$file" "$no_auth" 2>/dev/null || true
          } )
        else
          # Tracked: working-tree diff vs base (committed + staged + unstaged
          # changes all in one diff).
          diff_text=$(git diff --submodule=short "$base" -- ":(literal)$file" "$no_auth" 2>/dev/null || printf '')
        fi
      fi
      # diff_text for untracked was already captured above.
      # (D279) Count lines with wc, NOT by substituting the newlines out.
      # `${diff_text//$'\n'/}` builds a second copy of the whole diff, and on a
      # long line bash's substitution goes quadratic: MEASURED on a 200KB
      # single-line diff, the count alone took 37,063 ms while the git call
      # that produced the diff took 34 ms, the binary probe 30 ms and the jq
      # encode 35 ms. A 400KB diff never finished inside the 120s after_doing
      # budget, so the hook was killed and the snapshot lost silently — the
      # completion still succeeded and Review simply showed no diffs.
      #
      # The blowup needs newlines to be PRESENT, which is why this hid for so
      # long: the same substitution over a 400KB string containing NO newline
      # runs in 112 ms. A minified bundle, a single-line lockfile or a base64
      # asset is a handful of newlines in a very long line — exactly the shape
      # that is slowest.
      #
      # `printf '%s\n' | wc -l | tr -d ' '` is the idiom this file already
      # uses in four other places; the tr strips the leading pad BSD wc emits.
      # It is arithmetically identical to the old expression — newline count
      # plus one — because printf appends the terminator wc counts on: verified
      # equal for empty, one-line, trailing-newline, no-trailing-newline, and
      # at the 499/500/501/750 truncation boundaries. Same count, 30 ms.
      local line_count=0
      if [ -n "$diff_text" ]; then
        line_count=$(printf '%s\n' "$diff_text" | wc -l | tr -d ' ')
      fi
      if [ "$line_count" -gt "$max_lines" ]; then
        local truncated
        truncated=$(printf '%s\n' "$diff_text" | head -n $((max_lines - 1)))
        diff_text="${truncated}
${trunc_marker}"
      fi
    fi

    # The diff goes in on stdin: other local users can read arguments (D599).
    printf '%s' "$diff_text" | jq -Rs --arg path "$file" '{path: $path, diff: .}' >> "$jsonl_file"
  done

  if [ -s "$jsonl_file" ]; then
    jq -s '.' < "$jsonl_file"
  else
    printf '[]\n'
  fi
  rm -f "$jsonl_file"
}

# (W1457) Record the claim-time dirty baseline: every path already modified
# (vs the fresh TASK_BASE_REF) or untracked at claim time, with its current
# blob hash, one `<hash> <path>` line each. capture_changed_files consults
# this to exclude pre-existing unrelated edits from completion snapshots —
# unless the file changes again after claim (hash differs → included).
# Persisted on disk (claim and completion can happen in different sessions)
# and cleaned up with the other hook artifacts. Best-effort: any failure
# leaves an absent/empty baseline, which capture treats as "no exclusion".
record_dirty_baseline() {
  local _base="$1"
  local _bl_file="$PROJECT_DIR/.stride-dirty-baseline"
  rm -f "$_bl_file" 2>/dev/null || true
  command -v git > /dev/null 2>&1 || return 0
  [ -n "$_base" ] || return 0
  # (D278) -z here too, and for a reason beyond this function's own
  # correctness: capture_changed_files string-compares each baseline path
  # against its own now-RAW path. Left quoted, the two spellings could never
  # match for a non-ASCII path, so the W1457 pre-existing-edit filter would go
  # silently inert for exactly those files — fixing the capture alone would
  # have introduced that. The file stays `<hash> <path>` newline-delimited;
  # only the spelling of <path> changes.
  #
  # (D286) The divergence this comment used to record is CLOSED. For one window
  # the two executors disagreed here: bash recorded the baseline RAW and
  # captured RAW, while the PowerShell twin's Write-DirtyBaseline still listed
  # WITHOUT -z, recording QUOTED against its own RAW capture (W2100) and leaving
  # the W1457 filter inert for non-ASCII paths on Windows only. That was a
  # follow-up rather than a bash-side fix, and D286 closed it: Write-DirtyBaseline
  # now lists with -z and splits on NUL through the same Split-NulList this side
  # mirrors. Both executors record RAW and capture RAW.
  #
  # The pair must stay in step. Fixing one side alone is what created the
  # divergence in the first place, and the failure it produced was silent —
  # over-report is the safe direction, so nothing was ever loud about it.
  local -a _paths=()
  local _p _h
  while IFS= read -r -d '' _p; do
    [ -n "$_p" ] && _paths+=("$_p")
  done < <( (cd "$PROJECT_DIR" 2>/dev/null && {
    git diff --name-only -z "$_base" 2>/dev/null
    git ls-files --others --exclude-standard -z 2>/dev/null
  }) || true )
  [ "${#_paths[@]}" -gt 0 ] || return 0
  for _p in "${_paths[@]}"; do
    [ -z "$_p" ] && continue
    if [ -f "$PROJECT_DIR/$_p" ]; then
      _h=$( (cd "$PROJECT_DIR" && git hash-object -- "$_p") 2>/dev/null || echo "unhashable")
    else
      _h="absent"
    fi
    printf '%s %s\n' "$_h" "$_p"
  done | stride_state_write "$_bl_file"
  return 0
}

# (D142) Trust guard for the snapshot base ref. TASK_BASE_REF is supposed to
# be the task branch point — the commit HEAD pointed at right after the
# ## before_doing section finished (post-pull). A value inherited from a
# previous task or session can predate commits that arrived via the
# before_doing pull; diffing from it would span ANOTHER clone's completed
# task (the D132/W1678 incident). Rules, in order:
#   1. empty or unresolvable base            → recompute from the branch point
#   2. base is not an ancestor of HEAD       → recompute (e.g. rebased away)
#   3. base is a STRICT ancestor of the task branch point → recompute — the
#      range base..HEAD would include commits pulled from origin. A plain
#      is-ancestor-of-HEAD check cannot catch this: the D132 stale base WAS
#      an ancestor of HEAD.
# "Task branch point" = merge-base of HEAD and the origin default branch.
# Without an origin branch there is no branch point to judge against (and no
# cross-clone pull is possible), so the base passes through unchanged and
# capture_changed_files keeps its own HEAD~1 fallback. Recomputes are
# announced on stderr — never silently. Prints the base to use on stdout.
resolve_snapshot_base() {
  local _base="${1:-}" _bp="" _remote_head="" _c _reason="" _base_sha=""
  if ! command -v git > /dev/null 2>&1 \
    || ! git rev-parse --verify --quiet HEAD > /dev/null 2>&1; then
    printf '%s' "$_base"
    return 0
  fi
  _remote_head=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)
  _remote_head="${_remote_head#refs/remotes/}"
  if [ -z "$_remote_head" ]; then
    for _c in origin/main origin/master; do
      if git rev-parse --verify --quiet "$_c" > /dev/null 2>&1; then
        _remote_head="$_c"
        break
      fi
    done
  fi
  [ -n "$_remote_head" ] && _bp=$(git merge-base HEAD "$_remote_head" 2>/dev/null || true)
  if [ -z "$_bp" ]; then
    printf '%s' "$_base"
    return 0
  fi

  if [ -z "$_base" ] || ! _base_sha=$(git rev-parse --verify --quiet "$_base^{commit}" 2>/dev/null); then
    _reason="empty or unresolvable"
  elif ! git merge-base --is-ancestor "$_base_sha" HEAD 2>/dev/null; then
    _reason="not an ancestor of HEAD"
  elif [ "${TASK_BASE_REF_TRUSTED:-}" != "1" ] \
    && [ "$_base_sha" != "$_bp" ] \
    && git merge-base --is-ancestor "$_base_sha" "$_bp" 2>/dev/null; then
    # Rule 3 judges only INHERITED bases (no trust marker): a base the
    # current claim's post-before_doing capture wrote IS the branch point by
    # construction, and origin/main may legitimately have advanced past it
    # when the workflow pushes its own task commits before completing.
    _reason="older than the task branch point, so the diff would span commits pulled from origin"
  fi
  if [ -z "$_reason" ]; then
    printf '%s' "$_base"
    return 0
  fi
  printf 'stride-hook: TASK_BASE_REF %s is not trustworthy (%s); recomputed the snapshot base from the task branch point: %s\n' \
    "${_base:-<empty>}" "$_reason" "$_bp" >&2
  printf '%s' "$_bp"
}

# (W2993) Should this completion send no diff at all? True only when the
# server said the task needs no review: TASK_NEEDS_REVIEW is "false" (or "0",
# in any case) in the env cache the claim response wrote, or in the server's
# hook env for this phase, which overrides the cache. An ABSENT or empty flag
# is NOT false: an older server never sends it, and treating that as "skip"
# would guess, so it uploads and the server's own discard rule decides. The
# flag is read only from that environment, never from task text. Bash 3.2:
# a case list, no ${v,,}.
#
# $1 is the task being completed (the /complete URL's id). The cache holds ONE
# last-write-wins TASK_NEEDS_REVIEW, written beside TASK_ID by the same claim,
# so after a nested claim or a stale one (D127) the flag may be another
# task's. The skip is honoured only when the cache's TASK_ID is that task;
# otherwise this returns "upload", the safe default.
task_skips_diff_upload() {
  local _target="${1:-}" _v="${TASK_NEEDS_REVIEW:-}"
  [ -n "$_v" ] || return 1
  [ -n "$_target" ] && [ "${TASK_ID:-}" = "$_target" ] || return 1
  # Same normalisation as the ps1 twin: case-insensitive, and blanks and
  # single quotes stripped from both ends only (never from the middle).
  while :; do case "$_v" in [[:space:]\']*) _v=${_v#?} ;; *) break ;; esac; done
  while :; do case "$_v" in *[[:space:]\']) _v=${_v%?} ;; *) break ;; esac; done
  _v=$(printf '%s' "$_v" | tr '[:upper:]' '[:lower:]')
  case "$_v" in
    false | 0) return 0 ;;
  esac
  return 1
}

# Helper: PUT the on-disk snapshot ($PROJECT_DIR/.stride-changed-files.json)
# to /api/tasks/<id>/changed_files. We send the transport-encoded envelope
# {"changed_files":{"encoding":"base64","data":"<b64>"}} rather than the raw
# array so an edge request filter does not misread a code diff as an attack
# and drop the upload (D61). The server decodes it back to the same list. The
# base64 MUST be single-line so the value is valid inside the JSON string
# (strip any wrap newlines). When base64 is unavailable we fall back to the
# raw {"changed_files":[...]} shape — a bare top-level array would land at
# params['_json'] and persist as NULL. Prints the HTTP code on stdout ('000'
# on transport failure), warns on stderr for non-2xx, always returns 0.
# (W2993) Deletes the snapshot file after a 2xx and keeps it otherwise.
# Shared by finalize_after_doing and the before_review self-heal (W1094) —
# callers MUST capture stdout or the code would leak into the hook's
# structured-JSON stdout contract.
# (D599) Neither the token nor the diff is ever a curl argument, which any local
# user can read in the process list: the token goes in on stdin and the body
# from a 0600 temporary file, deleted once curl returns.
upload_changed_files_snapshot() {
  local _task_id="$1" _api_base="$2" _token="$3"
  local _snap="$PROJECT_DIR/.stride-changed-files.json" _b64="" _http_code=000
  _bodyf=""
  if command -v base64 > /dev/null 2>&1; then
    _b64=$(base64 < "$_snap" 2>/dev/null | tr -d '\r\n')
  fi

  # Every caller runs this in a command substitution, so the traps cover that
  # subshell alone: the file goes when it ends, an interrupt included. _bodyf is
  # not local, so that the EXIT trap can still read it.
  trap 'rm -f "$_bodyf" 2>/dev/null' EXIT
  trap 'exit 1' HUP INT TERM
  _bodyf=$(umask 077 && mktemp "${TMPDIR:-/tmp}/stride-upload.XXXXXX" 2>/dev/null) || _bodyf=""
  if [ -n "$_bodyf" ]; then
    if {
      if [ -n "$_b64" ]; then
        printf '{"changed_files":{"encoding":"base64","data":"%s"}}' "$_b64"
      else
        printf '{"changed_files":' && cat "$_snap" && printf '}'
      fi
    } > "$_bodyf" 2>/dev/null; then
      _http_code=$(printf 'Authorization: Bearer %s\n' "$_token" | curl -q -s --globoff $(stride_no_proxy "$_api_base") \
        --proto '=http,https' --connect-timeout 5 --max-time 30 -o /dev/null -w '%{http_code}' \
        -X PUT -H 'Content-Type: application/json' -H @- --data-binary "@$_bodyf" \
        "$_api_base/api/tasks/$_task_id/changed_files" 2>/dev/null) || _http_code=000
    fi
    rm -f "$_bodyf" 2>/dev/null || true
  fi

  # Surface a failed upload instead of dropping it silently. The diff is
  # non-fatal to completion, so we warn rather than abort.
  # (W2993) A 2xx means the server holds the diff, so the local copy in the
  # working tree has done its job and is removed. Any other outcome ('000', a
  # non-2xx) keeps it for the before_review retry.
  case "$_http_code" in
    2*) rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true ;;
    *)
      printf 'stride-hook: changed_files upload failed (HTTP %s) for task %s\n' \
        "$_http_code" "$_task_id" >&2
      ;;
  esac
  printf '%s' "$_http_code"
  return 0
}

# Helper: record the outcome of a changed_files PUT attempt (W1094) so the
# before_review self-heal can verify it on a fresh timeout budget. Task id,
# HTTP code, and (D142) the trust-guard-resolved snapshot base ONLY — never
# the URL or bearer token (the file lives untracked in the project root
# alongside the other .stride artifacts). The base lets the self-heal reuse
# the after_doing-time judgment instead of re-resolving against origin refs
# the section's own `git push` may have moved.
record_diff_upload_state() {
  {
    printf 'task_id=%s\n' "$1"
    printf 'http_code=%s\n' "$2"
    if [ -n "${3:-}" ]; then
      printf 'base=%s\n' "$3"
    fi
  } | stride_state_write "$PROJECT_DIR/.stride-diff-upload-state" || true
}

# --- Bash-command routing (D220) ---
# Decide which .stride.md lifecycle section a Claude Code Bash tool call should
# run. THE COMMAND TEXT IS UNTRUSTED ROUTING INPUT: a changed_files PUT carries a
# raw code diff, and a heredoc writing documentation can contain the completion
# curl verbatim, so "the string contains /api/tasks/<id>/complete" is not
# evidence that the call IS a completion. Before D220 it was treated as such, and
# a plain `echo`, a `grep`, and a python heredoc each ran real
# commit/checkout/merge/branch-delete sections and drove a live API write against
# an id scraped out of prose.
#
# Routing now requires ALL of:
#   1. curl/wget in COMMAND position of a shell segment — outside every quoted
#      string and outside every heredoc body;
#   2. the endpoint as the TAIL of a URL in an ARGUMENT position of that client
#      (option values for -d/-H/-o/... are consumed, so a payload cannot supply
#      the request URL);
#   3. an HTTP method consistent with the endpoint (claim POST; complete and
#      mark_reviewed PATCH or POST) — the guard that keeps a
#      PUT .../changed_files whose diff mentions a completion URL from routing as
#      a completion, and that drops a bare GET probe of /complete.
#
# Deliberately lenient where a miss would be SILENT: an unresolvable method
# (-X "$METHOD") is allowed WHEN the call also carries a body, because a
# completion that quietly stops firing after_doing removes the quality gate
# entirely. Everything it cannot parse routes NOWHERE: running the wrong section
# runs real git state changes, running none only misses a gate.
#
# REFUSED INSTEAD (D473) — forms this scan cannot route but the PreToolUse guard
# recognises and refuses, so a lifecycle request in one of them is never sent
# with its sections silently skipped (stride_unrouted_lifecycle, below):
#   * a URL assembled by command substitution, e.g. "$(echo $U)/api/tasks/1/complete",
#     or any other `$(`, or a multi-line quoted payload, before the curl's URL;
#   * a curl after a quoted command substitution or an apostrophe in a comment,
#     either of which can leave this scan in the wrong quote state;
#   * an arithmetic left shift on a line BEFORE the call, `V=$((1<<3))`: the
#     heredoc walk reads `<<` outside quotes as an opener and swallows to the
#     matching word. (On the SAME line it is harmless — opener lines are kept.)
#
# ACCEPTED MISSES — forms that DO issue a lifecycle request but route nowhere
# and are not refused either. None is reachable from payload or diff text, and
# each is a decision rather than an oversight:
#   * a lifecycle call made by anything but curl/wget — `bash -c 'curl …'`, a
#     curl inside a script file, `echo $URL | xargs curl`, python/requests;
#   * a URL whose /api/tasks/<id>/<action> path is not spelled out in one word
#     or one variable, e.g. B="$U/api/tasks" then "$B/1/complete";
#   * a URL variable ASSIGNED TWICE in one command — which branch bash took is
#     not knowable here, and guessing decides both the section and the task the
#     changed_files diff is PUT to, so resolution is declined outright;
#   * wget's `-b -c -d -E -F -H -K -m -r -x`, which take no value there but do in
#     curl, so one placed immediately before the URL swallows it, alone or as the
#     last letter of a word of short options: `-qc`, and `-nc -nd -nH`, which are
#     single options to wget. Keying the option table off the client would double
#     the surface that must stay byte-identical between this file and the .ps1
#     mirror;
#   * a URL variable assigned through a builtin (`export U=…`, `declare U=…`) in
#     a command of its own, because only a bare assignment is recorded;
#   * a `$(curl …)` in an unquoted heredoc body, which bash runs: heredoc bodies
#     are payload text here, and reading them as commands is what D220 removed.

# Advance $_SR_Q ("" | sq | dq) across the quote characters of $1. With a second
# argument, stop as soon as the state returns to "" and leave the unconsumed
# remainder in $_SR_REST (lets the scanner skip a multi-line payload in one
# call).
#
# Backslash escapes ARE modelled, and must be: outside single quotes a backslash
# escapes the next character, so a JSON payload's \" does NOT close the enclosing
# double quote. Ignoring that flips the tracker OUT of quoting on an odd number
# of \" and lets payload text be scanned as syntax — a FAIL-OPEN bug that
# re-enables the original D220 misroute for a -d value placed before the URL.
_stride_quotes() {
  _q_r="$1"
  _q_stop="${2:-}"
  _SR_REST=""
  case "$_q_r" in *\'*|*\"*|*\\*) : ;; *) return 0 ;; esac
  # A huge token (an inline JSON payload) is first collapsed so the loop stays
  # O(specials^2) instead of O(bytes*specials). Every run of ordinary characters
  # becomes a single '.', which preserves ADJACENCY — the one property escape
  # handling depends on — where a quote-only reduction would falsely make a
  # backslash adjacent to a later quote. Measured worst case: an 82 KB inline
  # payload carrying 8000 quote characters costs ~2.5s here (0.7s in the ps1
  # mirror, which can scan characters directly). Ordinary commands cost ~10ms,
  # and the /api/tasks/ fast path in stride_route_command means the vast
  # majority never reach this function at all.
  if [ -z "$_q_stop" ] && [ "${#_q_r}" -gt 512 ]; then
    _q_r=$(printf '%s' "$_q_r" | sed "s/[^\"'\\\$]\{1,\}/./g")
  fi
  while :; do
    case "$_q_r" in *\'*|*\"*|*\\*) : ;; *) break ;; esac
    # Whichever of ' " \ comes first is the next significant character.
    # Comparing %%-trimmed prefix lengths avoids a bracket set containing quotes.
    _q_a="${_q_r%%\'*}"
    _q_b="${_q_r%%\"*}"
    _q_e="${_q_r%%\\*}"
    _q_c="'"; _q_n="${#_q_a}"
    if [ "${#_q_b}" -lt "$_q_n" ]; then _q_c='"'; _q_n="${#_q_b}"; fi
    if [ "${#_q_e}" -lt "$_q_n" ]; then _q_c='\'; _q_n="${#_q_e}"; fi
    case "$_q_c" in
      "'") _q_r="${_q_r#"$_q_a"?}" ;;
      '"') _q_r="${_q_r#"$_q_b"?}" ;;
      *)   _q_r="${_q_r#"$_q_e"?}" ;;
    esac
    case "$_SR_Q" in
      "")  case "$_q_c" in
             # $'...' is ANSI-C quoting, where \' does NOT close the string —
             # treating it as a plain '...' exits quoting early and lets the rest
             # of the token be scanned as syntax.
             "'") case "$_q_a" in *\$) _SR_Q=aq ;; *) _SR_Q=sq ;; esac ;;
             '"') _SR_Q=dq ;;
             *)   _q_r="${_q_r#?}" ;;    # unquoted \x — x is literal, never syntax
           esac ;;
      sq)  case "$_q_c" in "'") _SR_Q="" ;; esac ;;   # no escapes inside ' '
      aq)  case "$_q_c" in
             "'") _SR_Q="" ;;
             '\') _q_r="${_q_r#?}" ;;     # \' inside $'...' does NOT close it
           esac ;;
      *)   case "$_q_c" in
             '"') _SR_Q="" ;;
             '\') _q_r="${_q_r#?}" ;;     # \" inside " " does NOT close it
           esac ;;
    esac
    if [ -n "$_q_stop" ] && [ -z "$_SR_Q" ]; then
      _SR_REST="$_q_r"
      return 0
    fi
  done
  return 0
}

# Record NAME=VALUE seen in command position, but only when VALUE names the API —
# the list stays at zero or one entry in practice, so the lookup below is cheap.
_stride_record_var() {
  _rv_n="${1%%=*}"
  _rv_v="${1#*=}"
  while :; do case "$_rv_v" in \"*|\'*) _rv_v="${_rv_v#?}" ;; *) break ;; esac; done
  while :; do case "$_rv_v" in *\"|*\'|*\;) _rv_v="${_rv_v%?}" ;; *) break ;; esac; done
  # A SECOND assignment to the same name means the effective value depends on
  # control flow we do not evaluate (`if …; then URL=A; else URL=B; fi`). Record
  # an empty sentinel so the lookup declines to resolve rather than guessing
  # which branch bash took — that guess decides both which section runs and
  # which task the changed_files diff is PUT to. Declining means the URL token
  # keeps its literal `$NAME` form, which carries no /api/tasks/, so NO section
  # fires at all — not "the right section with a fallback id". That is the
  # deliberate fail-closed trade: a reassigned URL variable loses the gate.
  #
  # EVERY name is recorded, even when its value does not name the API, so the
  # sentinel is order-INDEPENDENT. Recording only API-valued names made it fire
  # for (api, other) but not for (other, api) — and the second ordering is the
  # common one (`if $DRY; then URL=noop; else URL=…/complete; fi`), which would
  # resolve and run commit/checkout/merge for a call that issued nothing.
  case "$_SR_NL$_s_vars" in
    *"$_SR_NL$_rv_n="*) _s_vars="$_rv_n=$_SR_NL$_s_vars"; return 0 ;;
  esac
  case "$_rv_v" in */api/tasks/*) : ;; *) _rv_v="" ;; esac
  # PREPEND so the lookup below finds the most recent assignment first.
  _s_vars="$_rv_n=$_rv_v$_SR_NL$_s_vars"
  return 0
}

# Print the recorded value of variable $1, or nothing.
_stride_var() {
  _lv_r="$_s_vars"
  while [ -n "$_lv_r" ]; do
    _lv_e="${_lv_r%%"$_SR_NL"*}"
    _lv_r="${_lv_r#"$_lv_e"}"
    _lv_r="${_lv_r#"$_SR_NL"}"
    case "$_lv_e" in "$1="*) printf '%s' "${_lv_e#*=}"; return 0 ;; esac
  done
  return 0
}

# Derive the heredoc delimiter from the text following `<<` (and any `-`),
# applying bash's word splitting AND quote removal in ONE pass.
#
# Both halves have to happen together. Splitting the word first and unquoting
# after cuts `<<'A B'` and `<<a\ b` at a QUOTED space, and cannot see the `$` of
# `$'…'` or `$"…"`; a delete-all-quotes reduction loses what a backslash escapes,
# so `<<E\'F` becomes EF. Every one of those yields a SHORTER delimiter than
# bash's — and a shorter delimiter can match a body line BEFORE bash's real
# terminator, ending the body early and leaving the rest of it, which is data in
# bash, to be scanned as syntax. That is fail-OPEN, not mere truncation.
#
# Sets _HD_D (delimiter), _HD_REST (unconsumed remainder) and _HD_ANY (1 when a
# word was present at all, so `<<''` still queues an empty delimiter — whose body
# ends at the first empty line — while `<< ;` queues nothing).
_stride_hd_delim() {
  _hd_i="$1"
  _HD_D=""; _HD_REST=""; _HD_ANY=0; _HD_UNSAFE=0
  _hd_st=""
  while [ -n "$_hd_i" ]; do
    _hd_c="${_hd_i%"${_hd_i#?}"}"
    _hd_i="${_hd_i#?}"
    case "$_hd_st" in
      sq) if [ "$_hd_c" = "'" ]; then _hd_st=""; else _HD_D="$_HD_D$_hd_c"; fi ;;
      aq) case "$_hd_c" in
            "'") _hd_st="" ;;
            # Inside $'…' bash INTERPRETS escape sequences: \n is a newline, \x41
            # is A. We do not implement that table. For \' \" \\ the ANSI-C
            # meaning IS the next character, so those agree; anything else would
            # render SHORTER than bash's delimiter, which dequeues the body early
            # — fail-open. Mark the word unsafe instead, so it never terminates
            # and the body is swallowed to EOF: fail-closed, like every other
            # form we cannot parse.
            '\') _hd_n="${_hd_i%"${_hd_i#?}"}"
                 case "$_hd_n" in
                   "'"|'"'|'\') : ;;
                   *) _HD_UNSAFE=1 ;;
                 esac
                 _HD_D="$_HD_D$_hd_n"; _hd_i="${_hd_i#?}" ;;
            *)   _HD_D="$_HD_D$_hd_c" ;;
          esac ;;
      dq) case "$_hd_c" in
            '"') _hd_st="" ;;
            # Inside " " bash removes the backslash ONLY before $ ` " \ and
            # newline; anywhere else both characters survive.
            '\') _hd_n="${_hd_i%"${_hd_i#?}"}"
                 case "$_hd_n" in
                   '$'|'`'|'"'|'\') _HD_D="$_HD_D$_hd_n"; _hd_i="${_hd_i#?}" ;;
                   *) _HD_D="$_HD_D\\" ;;
                 esac ;;
            *)   _HD_D="$_HD_D$_hd_c" ;;
          esac ;;
      *)  case "$_hd_c" in
            ' '|'	'|';'|'|'|'&'|'('|')'|'<'|'>')
              _HD_REST="$_hd_c$_hd_i"; return 0 ;;
          esac
          _HD_ANY=1
          case "$_hd_c" in
            '\') _HD_D="$_HD_D${_hd_i%"${_hd_i#?}"}"; _hd_i="${_hd_i#?}" ;;
            "'") _hd_st=sq ;;
            '"') _hd_st=dq ;;
            '$') case "$_hd_i" in
                   \'*) _hd_st=aq; _hd_i="${_hd_i#?}" ;;
                   \"*) _hd_st=dq; _hd_i="${_hd_i#?}" ;;
                   *)   _HD_D="$_HD_D\$" ;;
                 esac ;;
            *)   _HD_D="$_HD_D$_hd_c" ;;
          esac ;;
    esac
  done
  _HD_REST=""
  return 0
}

# Print $1 with every heredoc BODY removed. The opening line is KEPT (a curl can
# legitimately read its payload from `-d @- <<'JSON'`); everything up to and
# including the delimiter line is dropped. This is what stops an agent writing
# documentation ABOUT the completion curl from being routed as one — a doc line
# inside a heredoc sits at column 0 with clean quote state, so it satisfies every
# other requirement.
_stride_strip_heredocs() {
  printf '%s\n' "$1" | (
    # FIFO of pending "<dash>:<delimiter>" entries. A queue, not a single value:
    # bash allows several openers on one line (`cat <<A > x; cat <<B > y`) and
    # consumes their bodies in order, so tracking only the first leaves the
    # second body to be scanned as syntax.
    _hd_q=""
    # Quote state carried across lines, so a `<<` inside a string is not read as
    # an opener. Separate from the scanner's own $_SR_Q run: the two run in
    # different subshells of the pipeline below.
    _hd_state=""
    while IFS= read -r _hd_line; do
      if [ -n "$_hd_q" ]; then
        _hd_e="${_hd_q%%
*}"
        _hd_dash="${_hd_e%%:*}"
        _hd_delim="${_hd_e#*:}"
        _hd_t="$_hd_line"
        # dash "2" marks a delimiter we could not derive exactly (ANSI-C escapes
        # we do not interpret). It never matches, so the body is swallowed to
        # EOF — fail-closed, rather than dequeuing early on a rendering that is
        # not bash's and exposing the rest of the body to the scanner.
        if [ "$_hd_dash" = 2 ]; then continue; fi
        # bash strips only TABS for <<- ; stripping spaces too would let a
        # space-indented lookalike end the body early for us but not for bash.
        if [ -n "$_hd_dash" ]; then _hd_t="${_hd_t#"${_hd_t%%[!	]*}"}"; fi
        if [ "$_hd_t" = "$_hd_delim" ]; then
          _hd_q="${_hd_q#"$_hd_e"}"
          _hd_q="${_hd_q#
}"
        fi
        continue
      fi
      printf '%s\n' "$_hd_line"
      # Walk the line left to right. A positional scan, because `<<<` is a
      # here-string that must skip only ITSELF — testing the whole line and
      # skipping it wholesale lets a real heredoc on the same line go
      # unregistered.
      # The walk is QUOTE-AWARE: a `<<` inside a string is text (`echo "shift <<
      # END"`, `cout << x`), and treating it as an opener swallows lines until
      # one happens to equal the derived word — which can eat the opening quote
      # of a later payload and desynchronise the scanner's own tracker, or eat a
      # real completion curl and silently drop the after_doing gate.
      _hd_r="$_hd_line"
      while :; do
        case "$_hd_r" in *'<<'*) : ;; *) break ;; esac
        _hd_pre="${_hd_r%%<<*}"
        _SR_Q="$_hd_state"; _stride_quotes "$_hd_pre"; _hd_state="$_SR_Q"
        _hd_r="${_hd_r#*<<}"
        if [ -n "$_hd_state" ]; then continue; fi
        case "$_hd_r" in '<'*) _hd_r="${_hd_r#<}"; continue ;; esac
        case "$_hd_r" in -*) _hd_dash=1; _hd_r="${_hd_r#-}" ;; *) _hd_dash="" ;; esac
        _hd_a="${_hd_r#"${_hd_r%%[! 	]*}"}"
        _stride_hd_delim "$_hd_a"
        _hd_r="$_HD_REST"
        # Guard on "a word was present", not on the derived text: `<<''` and
        # `<<""` are valid heredocs whose body ends at the first EMPTY line.
        # Guarding on the derived text drops them entirely, leaving the body to
        # be scanned as syntax — the precondition this function exists to remove.
        if [ "$_HD_UNSAFE" -eq 1 ]; then _hd_dash=2; fi
        if [ "$_HD_ANY" -eq 1 ]; then _hd_q="$_hd_q$_hd_dash:$_HD_D
"; fi
      done
      _SR_Q="$_hd_state"; _stride_quotes "$_hd_r"; _hd_state="$_SR_Q"
    done
  )
}

# Start a fresh shell segment (new command position, no client, no URL).
_stride_seg_reset() {
  _s_pos=1; _s_client=""; _s_method=""; _s_implied=""
  _s_ep=""; _s_id=""; _s_urlseen=0; _s_next=""; _s_redir=0
  return 0
}

# Classify a candidate URL ARGUMENT. Only the FIRST argument-position token that
# contains /api/tasks/ is ever considered ($_s_urlseen), because that is curl's
# own request-URL semantic — so a later bare word inside a payload can neither
# override nor supply a target. The endpoint must be the TAIL of the path (a
# trailing / and a ?query are tolerated), which is why a completion URL embedded
# in a JSON value — {"u":".../complete"} — is not a request target.
_stride_take_url() {
  [ "$_s_urlseen" -eq 0 ] || return 0
  _u_t="$1"
  while :; do
    case "$_u_t" in \"*|\'*|\\*|\(*) _u_t="${_u_t#?}" ;; *) break ;; esac
  done
  while :; do
    case "$_u_t" in *\"|*\'|*\\|*,|*\;|*\)|*\`) _u_t="${_u_t%?}" ;; *) break ;; esac
  done
  # (D220) Pitfall 2 — the URL "may be written in a shell variable rather than as
  # a literal". `URL="$STRIDE_API_URL/api/tasks/$TASK_ID/complete"; curl -X PATCH
  # "$URL"` routed before this change and must keep routing; a silent miss here
  # would remove the after_doing gate entirely.
  case "$_u_t" in
    '$'*)
      _u_n="${_u_t#\$}"; _u_n="${_u_n#\{}"; _u_n="${_u_n%\}}"
      case "$_u_n" in
        "" | *[!A-Za-z0-9_]*) : ;;
        *) _u_v=$(_stride_var "$_u_n"); [ -z "$_u_v" ] || _u_t="$_u_v" ;;
      esac
      ;;
  esac
  case "$_u_t" in */api/tasks/*) : ;; *) return 0 ;; esac
  _s_urlseen=1
  _u_p="${_u_t%%\?*}"; _u_p="${_u_p%%#*}"; _u_p="${_u_p%/}"
  case "$_u_p" in */api/tasks/*) : ;; *) return 0 ;; esac   # only in the query or the fragment
  _u_r="${_u_p#*/api/tasks/}"
  if [ "$_u_r" = "claim" ]; then
    _s_ep=claim; _s_id=""
    return 0
  fi
  case "$_u_r" in */*) : ;; *) return 0 ;; esac
  _u_id="${_u_r%%/*}"
  _u_act="${_u_r#*/}"
  case "$_u_act" in complete|mark_reviewed) : ;; *) return 0 ;; esac
  [ -n "$_u_id" ] || return 0
  _s_ep="$_u_act"
  # (D127) Only a NUMERIC id is authoritative; $TASK_ID interpolation leaves it
  # empty and callers fall back to the env cache, exactly as before D220.
  case "$_u_id" in *[!0-9]*) _s_id="" ;; *) _s_id="$_u_id" ;; esac
  return 0
}

# Decide whether the segment accumulated so far is a real lifecycle call.
_stride_seg_eval() {
  [ -n "$_s_client" ] || return 0
  [ -n "$_s_ep" ] || return 0
  _e_m="$_s_method"
  [ -n "$_e_m" ] || _e_m="$_s_implied"
  [ -n "$_e_m" ] || _e_m=GET
  _e_m=$(printf '%s' "$_e_m" | tr -d "\"'" | tr '[:lower:]' '[:upper:]')
  # -X "$METHOD" cannot be resolved statically. Allow it — a silent non-firing
  # after_doing removes the quality gate entirely, which is worse than an
  # over-permissive method — but only when the call also carries a BODY. Every
  # documented lifecycle curl does; a bare read-only probe of the same URL does
  # not, and that probe should not run git commit/checkout/merge.
  case "$_e_m" in
    *'$'*|*'`'*|"")
      if [ -n "$_s_implied" ]; then _e_m=UNKNOWN; else _e_m=GET; fi ;;
  esac
  case "$_s_ep" in
    claim)
      case "$_e_m" in POST|UNKNOWN) : ;; *) return 0 ;; esac ;;
    complete|mark_reviewed)
      case "$_e_m" in PATCH|POST|UNKNOWN) : ;; *) return 0 ;; esac ;;
    *) return 0 ;;
  esac
  _s_hit="$_s_ep:$_s_id"
  return 0
}

# Decide a segment at the point where its command ENDS. curl refuses an option
# with no word left to be its value and sends nothing, so nothing may route
# (D478). Not for a `$(` or a backtick, where the pending value has only begun, and
# not for wget, where the word may be one of the flags the table reads as curl's.
_stride_seg_close() {
  [ "$_s_redir" -eq 0 ] || return 0
  case "$_s_client:$_s_next" in *:|wget:value) : ;; *) return 0 ;; esac
  _stride_seg_eval
  return 0
}

# Read one word of short options, alone (`-d`) or bundled (`-sSd`), the way curl
# does: letter by letter up to the first one that takes a value. The rest of the
# word is that value; only when nothing is left does the next word become it, so
# `-sSd @p` consumes `@p` and `-sSd@p` consumes nothing (D478). Every curl letter
# that takes a value is listed, because a letter this table does not know leaves
# its value to be read as the request URL.
#
# A `$` or a backtick ends the reading: what the shell puts there is not known
# here, so its letters decide nothing. An upload (T) is a body, but curl sends it
# as PUT, which no lifecycle endpoint accepts. The table is the same for wget, but
# what a body letter implies is not: to wget d and F are flags, and reading them as
# a POST would run a section for a plain GET.
_stride_short_options() {
  _so_w="${1#-}"
  _so_f="${_so_w%%[AbcCdDeEFHKmoPQrtTuUwxXyYz\$\`]*}"       # flags before it
  case "$_so_f" in *G*) _s_method=GET ;; esac
  # By length, not `#"$_so_f"`, which is quadratic in a long word.
  _so_w="${_so_w:${#_so_f}}"
  case "$_so_w" in ''|[\$\`]*) return 0 ;; esac
  _so_v="${_so_w:1}"
  case "$_so_w" in
    X*) if [ -n "$_so_v" ]; then _s_method="$_so_v"; else _s_next=method; fi
        return 0 ;;
    [dFT]*)
      if [ "$_s_client" = curl ] && [ -z "$_s_implied" ]; then
        case "$_so_w" in T*) _s_implied=PUT ;; *) _s_implied=POST ;; esac
      fi ;;
  esac
  [ -n "$_so_v" ] || _s_next=value
  return 0
}

# Read one option word of a client's command; return 1 when it is not an option.
# The long options of curl 8.22 that take a value are listed, for the reason the
# short ones are, and then wget's that curl does not have. `--method PATCH` in two
# words sets no method, as before D478: wget's `-O file` is a curl flag here, so
# reading more wget calls as lifecycle ones would let that file name be the URL.
_stride_option() {
  _o_t="$1"
  case "$_o_t" in --expand-*) _o_t="--${_o_t#--expand-}" ;; esac
  case "$_o_t" in
    --request)     _s_next=method ;;
    --url)         _s_next=url ;;
    --get)         _s_method=GET ;;
    --method=*)    _s_method="${_o_t#--method=}" ;;
    --request=*)   _s_method="${_o_t#--request=}" ;;
    --url=*)       _stride_take_url "${_o_t#--url=}" ;;
    --data|--data-raw|--data-binary|--data-ascii|--data-urlencode|--json|--form|--form-string|--post-data|--post-file|--body-data|--body-file)
      [ -n "$_s_implied" ] || _s_implied=POST
      _s_next=value ;;
    --upload-file)
      [ -n "$_s_implied" ] || _s_implied=PUT
      _s_next=value ;;
    --data=*|--data-raw=*|--data-binary=*|--data-ascii=*|--data-urlencode=*|--json=*|--post-data*|--post-file*|--body-data*|--body-file*)
      [ -n "$_s_implied" ] || _s_implied=POST ;;
    --abstract-unix-socket|--alt-svc|--aws-sigv4|--cacert|--capath|--cert|--cert-type|\
    --ciphers|--config|--connect-timeout|--connect-to|--continue-at|--cookie|\
    --cookie-jar|--create-file-mode|--crlfile|--curves|--delegation|--dns-interface|\
    --dns-ipv4-addr|--dns-ipv6-addr|--dns-servers|--doh-url|--dump-header|--ech|\
    --egd-file|--engine|--etag-compare|--etag-save|--expect100-timeout|--ftp-account|\
    --ftp-alternative-to-user|--ftp-method|--ftp-port|--ftp-ssl-ccc-mode|\
    --happy-eyeballs-timeout-ms|--haproxy-clientip|--header|--hostpubmd5|\
    --hostpubsha256|--hsts|--httpsig-algo|--httpsig-headers|--httpsig-key|\
    --httpsig-keyid|--interface|--ip-tos|--ipfs-gateway|--keepalive-cnt|\
    --keepalive-time|--key|--key-type|--knownhosts|--krb|--libcurl|--limit-rate|\
    --local-port|--login-options|--mail-auth|--mail-from|--mail-rcpt|--max-filesize|\
    --max-redirs|--max-time|--netrc-file|--noproxy|--oauth2-bearer|--output|\
    --output-dir|--parallel-max|--parallel-max-host|--pass|--pinnedpubkey|--preproxy|\
    --proto|--proto-default|--proto-redir|--proxy|--proxy-cacert|--proxy-capath|\
    --proxy-cert|--proxy-cert-type|--proxy-ciphers|--proxy-crlfile|--proxy-header|\
    --proxy-key|--proxy-key-type|--proxy-pass|--proxy-pinnedpubkey|--proxy-service-name|\
    --proxy-tls13-ciphers|--proxy-tlsauthtype|--proxy-tlspassword|--proxy-tlsuser|\
    --proxy-user|--proxy1.0|--pubkey|--quote|--random-file|--range|--rate|--referer|\
    --request-target|--resolve|--retry|--retry-delay|--retry-max-time|--sasl-authzid|\
    --service-name|--sigalgs|--socks4|--socks4a|--socks5|--socks5-gssapi-service|\
    --socks5-hostname|--speed-limit|--speed-time|--ssl-sessions|--stderr|\
    --telnet-option|--tftp-blksize|--time-cond|--tls-max|--tls13-ciphers|--tlsauthtype|\
    --tlspassword|--tlsuser|--trace|--trace-ascii|--trace-config|--unix-socket|\
    --upload-flags|--url-query|--user|--user-agent|--variable|--vlan-priority|\
    --write-out)
      _s_next=value ;;
    --accept|--accept-regex|--append-output|--base|--bind-address|--bind-dns-address|\
    --ca-certificate|--ca-directory|--certificate|--certificate-type|--compression|\
    --crl-file|--cut-dirs|--default-page|--directory-prefix|--dns-timeout|--domains|\
    --exclude-directories|--exclude-domains|--execute|--follow-tags|--ftp-password|\
    --ftp-user|--hsts-file|--http-password|--http-user|--ignore-tags|\
    --include-directories|--input-file|--input-metalink|--level|--load-cookies|\
    --local-encoding|--max-redirect|--metalink-index|--method|--output-document|\
    --output-file|--password|--prefer-family|--preferred-location|--private-key|\
    --private-key-type|--progress|--proxy-password|--quota|--read-timeout|--regex-type|\
    --reject|--reject-regex|--rejected-log|--remote-encoding|--report-speed|\
    --restrict-file-names|--retry-on-http-error|--save-cookies|--secure-protocol|\
    --start-pos|--timeout|--tries|--wait|--waitretry|--warc-dedup|--warc-file|\
    --warc-header|--warc-max-size|--warc-tempdir)
      _s_next=value ;;
    -[!-]*)        _stride_short_options "$_o_t" ;;
    -*)            : ;;
    *)             return 1 ;;
  esac
  return 0
}

# Read one word of a client's command: a redirection, the value a pending option
# waits for, or an option. Return 1 when it is none of them, so it may be the URL.
#
# The shell takes redirections away before the client sees its words, so one is
# never an option's value: `-sSd 2>&1` leaves -sSd without one, and
# `-sSH 2> f hdr` gives it `hdr`. Nor is its target a request URL:
# `curl ... > /tmp/api/tasks/9/complete` must not be read as one. `<(` and `>(`
# are not redirections but words.
_stride_word() {
  if [ "$_s_redir" -eq 1 ]; then _s_redir=0; return 0; fi      # its target
  _w_t="$1"
  case "$_w_t" in
    '<('*|'>('*) : ;;
    *'<'*|*'>'*)
      # An unquoted operator at the end of the word takes the next one as target.
      if [ -z "$_SR_Q" ]; then
        case "$_w_t" in
          *\\'<'|*\\'>') : ;;
          *'<'|*'>'|*'<&'|*'>&'|*'>|'|*'<<-') _s_redir=1 ;;
        esac
      fi
      case "$_w_t" in
        '<'*|'>'*|'&>'*) return 0 ;;
        [0-9]*)
          _w_r="${_w_t#"${_w_t%%[!0-9]*}"}"
          case "$_w_r" in '<'*|'>'*) return 0 ;; esac ;;
        # One glued to an option word: `-sSd>f`.
        *[\"\'\\]*|*'<('*|*'>('*) : ;;
        -*) _w_t="${_w_t%%&>*}"; _w_t="${_w_t%%[<>]*}" ;;
      esac ;;
  esac
  if [ -n "$_s_next" ]; then
    case "$_s_next" in
      method) _s_method="$_w_t" ;;
      url)    _stride_take_url "$_w_t" ;;
    esac
    _s_next=""
    return 0
  fi
  if _stride_option "$_w_t"; then return 0; fi
  case "$_w_t" in *'<'*|*'>'*) return 0 ;; esac                # attached: url>f
  return 1
}

# Read heredoc-stripped lines on stdin; print "<endpoint>:<numeric-id>" for the
# first real lifecycle call found, nothing otherwise.
_stride_scan_stream() {
  _SR_Q=""; _s_pend=""; _s_hit=""; _s_vars=""
  _stride_seg_reset
  _s_hadf=0
  case "$-" in *f*) _s_hadf=1 ;; esac
  set -f
  while IFS= read -r _s_line; do
    # A CRLF command would otherwise carry \r into the final token and never
    # match a URL tail (the ps1 mirror splits on \r?\n, so this keeps the two
    # deciding alike).
    _s_line="${_s_line%"$_SR_CR"}"
    # Join backslash continuations FIRST: the documented completion curl spans
    # five physical lines and its URL is not always on the `curl` line.
    case "$_s_line" in *\\) _s_pend="$_s_pend${_s_line%?} "; continue ;; esac
    _s_line="$_s_pend$_s_line"; _s_pend=""

    if [ -n "$_SR_Q" ]; then
      # Inside a multi-line quoted string (a -d '<diff>' payload): no command
      # position exists here. Jump to wherever the quote closes.
      _stride_quotes "$_s_line" stop
      if [ -n "$_SR_Q" ]; then continue; fi
      _s_line="$_SR_REST"
    else
      _stride_seg_close
      if [ -n "$_s_hit" ]; then break; fi
      _stride_seg_reset
    fi

    # A logical line with no /api/tasks/ can never produce a hit; only its
    # quote-state effect matters. Once a variable holding an API URL has been
    # recorded, though, a later line can name it without mentioning the path.
    case "$_s_line" in
      */api/tasks/*) : ;;
      # A line carrying an assignment must be tokenised even when it names no
      # API path: skipping it hides the FIRST of two assignments, so the second
      # looks like a first, no ambiguity sentinel is recorded, and a
      # branch-dependent URL resolves after all. That is the whole multi-line
      # layout — `if $DRY; then URL=noop; else URL=…/complete; fi` — which the
      # one-line tests cannot reach.
      [A-Za-z_]*=*|*' '[A-Za-z_]*=*|*'	'[A-Za-z_]*=*) : ;;
      *) if [ -z "$_s_vars" ]; then _stride_quotes "$_s_line"; continue; fi ;;
    esac

    set -- $_s_line
    for _s_tok do
      _s_qb="$_SR_Q"
      _stride_quotes "$_s_tok"
      # A token that BEGAN inside a quoted string is payload text, never syntax.
      if [ -n "$_s_qb" ]; then continue; fi

      case "$_s_tok" in
        *'$('*) _s_tok="${_s_tok##*\$\(}"
                _stride_seg_eval
                if [ -n "$_s_hit" ]; then break; fi
                _stride_seg_reset
                if [ -z "$_s_tok" ]; then continue; fi ;;
        *'`'*)  _s_tok="${_s_tok##*\`}"
                _stride_seg_eval
                if [ -n "$_s_hit" ]; then break; fi
                _stride_seg_reset
                if [ -z "$_s_tok" ]; then continue; fi ;;
      esac

      case "$_s_tok" in
        ';'|';;'|'&'|'&&'|'|'|'||'|'|&'|'('|')'|'{'|'}'|'!'|then|else|elif|do|done|fi)
          _stride_seg_close
          if [ -n "$_s_hit" ]; then break; fi
          _stride_seg_reset
          continue ;;
        *\;*)                       # `cd foo;curl ...` with no space
          # `URL=...;` puts the assignment and the separator in one token, so
          # capture the prefix before discarding it.
          _s_pre="${_s_tok%%\;*}"
          case "$_s_pre" in
            [A-Za-z_]*=*)
              case "${_s_pre%%=*}" in
                *[!A-Za-z0-9_]*) : ;;
                *) _stride_record_var "$_s_pre" ;;
              esac ;;
          esac
          # The text before the `;` still belongs to this command, as an option
          # or an option's value. A URL glued to the `;` is dropped, as before
          # D478: the guard refuses that call, and reading it here would let a
          # quoted `a;b` supply the URL.
          if [ -n "$_s_client" ] && [ -n "$_s_pre" ]; then
            case "$_s_next:$_s_pre" in
              url:*|:--url=*|:--expand-url=*) _s_next="" ;;
              *) _stride_word "$_s_pre" || : ;;
            esac
          fi
          _stride_seg_close
          if [ -n "$_s_hit" ]; then break; fi
          _stride_seg_reset
          _s_tok="${_s_tok##*\;}"
          if [ -z "$_s_tok" ]; then continue; fi ;;
      esac

      if [ "$_s_pos" -eq 1 ]; then
        # `(curl ...)` in a subshell — the paren opens a new command position.
        # NOT `{`: it is a reserved word requiring a following space, so it
        # already arrives as its own separator token. Stripping it here would
        # only make a syntactically broken `{curl` route.
        while :; do case "$_s_tok" in \(*) _s_tok="${_s_tok#?}" ;; *) break ;; esac; done
        if [ -z "$_s_tok" ]; then continue; fi
        case "$_s_tok" in
          -*) continue ;;                                   # nice -n, timeout -k
          [0-9]*) case "$_s_tok" in *[!0-9smhd.]*) : ;; *) continue ;; esac ;;
        esac
        case "$_s_tok" in                                   # VAR=value prefix
          [A-Za-z_]*=*)
            case "${_s_tok%%=*}" in
              *[!A-Za-z0-9_]*) : ;;
              *) _stride_record_var "$_s_tok"; continue ;;
            esac ;;
        esac
        case "${_s_tok##*/}" in
          env|sudo|command|builtin|exec|nohup|nice|stdbuf|timeout|time|if|while|until)
            continue ;;
          curl|curl.exe|wget|wget.exe)
            _s_client="${_s_tok##*/}"; _s_client="${_s_client%.exe}"
            _s_pos=0; continue ;;
          *)
            _s_pos=0; _s_client=""; continue ;;             # another program owns it
        esac
      fi

      [ -n "$_s_client" ] || continue

      _stride_word "$_s_tok" || _stride_take_url "$_s_tok"
    done
    if [ -n "$_s_hit" ]; then break; fi
  done
  if [ -z "$_s_hit" ]; then _stride_seg_close; fi
  [ "$_s_hadf" -eq 1 ] || set +f
  if [ -n "$_s_hit" ]; then printf '%s\n' "$_s_hit"; fi
  return 0
}

# THE single routing entry point (D220). $1 = pre|post (empty for an id-only
# query), $2 = the Bash command. Sets STRIDE_ROUTE_ENDPOINT / STRIDE_ROUTE_HOOK /
# STRIDE_ROUTE_TASK_ID; prints nothing, so callers need no subshell. All three
# routing sites read those globals, so they cannot drift apart.
stride_route_command() {
  _sr_phase="$1"
  _sr_cmd="$2"
  STRIDE_ROUTE_ENDPOINT=""
  STRIDE_ROUTE_HOOK=""
  STRIDE_ROUTE_TASK_ID=""
  # Fast path: the overwhelming majority of Bash calls never mention the API.
  case "$_sr_cmd" in */api/tasks/*) : ;; *) return 0 ;; esac
  _sr_hit=$(_stride_strip_heredocs "$_sr_cmd" | _stride_scan_stream)
  [ -n "$_sr_hit" ] || return 0
  # (D478) The scan cuts at spaces, so a piece of one shell word can pass for the
  # URL: `--json <(cat /tmp/api/tasks/7/complete) URL`, or `a\ https://...`. Ask it
  # again about the text _stride_normal_command lexes the way the shell does, and
  # route only where both agree. This can only withdraw a route. Text that does not
  # parse has no second reading.
  _sr_norm=$(printf '%s' "$_sr_cmd" | _stride_normal_command)
  if [ -n "$_sr_norm" ] \
    && [ "$(printf '%s\n' "$_sr_norm" | _stride_scan_stream)" != "$_sr_hit" ]; then
    return 0
  fi
  STRIDE_ROUTE_ENDPOINT="${_sr_hit%%:*}"
  STRIDE_ROUTE_TASK_ID="${_sr_hit#*:}"
  case "$_sr_phase:$STRIDE_ROUTE_ENDPOINT" in
    post:claim)         STRIDE_ROUTE_HOOK=before_doing ;;
    post:mark_reviewed) STRIDE_ROUTE_HOOK=after_review ;;
    post:complete)      STRIDE_ROUTE_HOOK=before_review ;;
    pre:complete)       STRIDE_ROUTE_HOOK=after_doing ;;
  esac
  return 0
}

# (D473) Rewrite a shell command so that _stride_scan_stream cannot lose its
# place in it: one output line per simple command, one token per shell word, no
# quotes, no heredoc bodies, no comments and no redirections. A command, process
# or complex parameter substitution becomes the opaque token $_STRIDE_SUBST_, and
# the commands INSIDE a command substitution are printed as lines of their own,
# because the shell runs them too. Any other character a quoted span holds that
# the scan would read as syntax (a space, a semicolon, a brace) becomes `_`.
#
# D471 is why this exists. Its runner wrote the URL as
# "$(/path/url.sh)/api/tasks/9137/complete": the scan treats a `$(` as the start
# of a new command, so it forgot the curl before reaching the URL, no section
# ran, and the completion landed with no gate and no diff.
#
# Reads the command on stdin. Prints NOTHING when the command does not parse (an
# unterminated quote or substitution), because text read in the wrong quote
# state must never decide anything. stride-hook.ps1's Get-StrideNormalCommand is
# its twin, rule for rule.
#
# awk, character by character in the C locale: the pure-bash quote walk costs
# seconds on a quote-dense command. The text is cut into 512-byte chunks first,
# because a substr() on the whole string is linear in its length.
_stride_normal_command() {
  LC_ALL=C awk '
    function ch(i) { return (i > n) ? "" : substr(C[int((i - 1) / 512)], (i - 1) % 512 + 1, 1) }
    # Frames: "c" a command list, "q" a double quote, "p" ${...}, "a" arithmetic.
    # OWN[d] is the command frame whose word a character read in frame d joins;
    # MUTE[d] drops it instead (the inside of ${...} is not part of the word).
    function push(t, close_by) {
      d++; T[d] = t; K[d] = close_by
      if (t == "c") {
        OWN[d] = d; MUTE[d] = 0; L[d] = ""; W[d] = ""; N[d] = 0; H[d] = 0; R[d] = 0; DROP[d] = 0
      } else {
        OWN[d] = OWN[d - 1]; DEPTH[d] = 0
        MUTE[d] = (t == "q") ? MUTE[d - 1] : 1
      }
    }
    function add(text,   f) {
      if (MUTE[d]) return
      f = OWN[d]; H[f] = 1
      # A URL is short: past 4096 characters a word is payload, and appending to
      # it one character at a time would be quadratic.
      if (N[f] < 4096) { W[f] = W[f] text; N[f] += length(text) }
    }
    function lit(c) { add(c ~ /[A-Za-z0-9_\/:?#.,%+=@~-]/ ? c : "_") }
    function endword(f) {
      if (!H[f]) return
      if (R[f]) R[f] = 0
      else L[f] = L[f] (L[f] == "" ? "" : " ") (W[f] == "" ? "_" : W[f])
      W[f] = ""; N[f] = 0; H[f] = 0
    }
    function endline(f) {
      endword(f); R[f] = 0
      if (L[f] != "" && !DROP[f]) OUT[++nout] = L[f]
      L[f] = ""
    }
    # i is on the opening quote of a single-quoted or $-quoted string.
    function single(ansi,   c) {
      if (!MUTE[d]) H[OWN[d]] = 1
      for (i++; i <= n; i++) {
        c = ch(i)
        if (c == "\047") return
        if (ansi && c == "\\") { i++; lit("_"); continue }
        lit(c)
      }
      bad = 1
    }
    # i is on a "$"; leaves i on the last character it consumed.
    function dollar(in_dq,   c, j, name) {
      c = ch(i + 1)
      if (c == "(") {
        add("$_STRIDE_SUBST_")
        if (ch(i + 2) == "(") { i += 2; push("a", "") } else { i++; push("c", ")") }
        return
      }
      if (c == "{") {
        name = ""
        for (j = i + 2; ch(j) ~ /[A-Za-z0-9_]/ && length(name) < 256; j++) name = name ch(j)
        if (name != "" && ch(j) == "}") { add("${" name "}"); i = j; return }
        add("$_STRIDE_SUBST_"); i++; push("p", ""); return
      }
      if (c == "\047" && !in_dq) { i++; single(1); return }
      if (c == "\"" && !in_dq) { i++; if (!MUTE[d]) H[OWN[d]] = 1; push("q", ""); return }
      add("$")
    }
    function tick() {
      if (K[OWN[d]] == "`") {
        if (T[d] != "c") { bad = 1; return }
        endline(d); d--; return
      }
      add("$_STRIDE_SUBST_"); push("c", "`")
    }
    # i is on the second "<" of a heredoc opener. The delimiter follows
    # _stride_hd_delim; one it cannot derive makes the whole text unparsable.
    function heredoc(   c, e, q, w, any, dash) {
      if (ch(i + 1) == "-") { dash = 1; i++ }
      while (ch(i + 1) == " " || ch(i + 1) == "\t") i++
      for (; i < n; i++) {
        c = ch(i + 1); e = ch(i + 2)
        if (q == "" && c ~ /[ \t\r\n;&|<>()]/) break
        any = 1
        if (c == "\\" && q != "\047") {
          if (e == "" || e == "\n") { bad = 1; return }
          if (q == "a" && !index("\047\"\\", e)) { bad = 1; return }
          if (q == "\"" && !index("$`\"\\", e)) { w = w c; continue }
          i++; w = w e; continue
        }
        if (q != "") { if (c == (q == "a" ? "\047" : q)) q = ""; else w = w c; continue }
        if (c == "$" && (e == "\047" || e == "\"")) { i++; q = (e == "\"") ? e : "a"; continue }
        if (c == "\047" || c == "\"") q = c; else w = w c
      }
      if (!any || q != "") { bad = 1; return }
      HD[++hdn] = w; HDASH[hdn] = dash
    }
    # i is on a newline: skip the bodies of every heredoc opened before it.
    function bodies(   line, c) {
      for (; hd < hdn; hd++) {
        while (i < n) {
          line = ""
          for (i++; i <= n; i++) {
            c = ch(i)
            if (c == "\n") break
            if (c == "\t" && line == "" && HDASH[hd + 1]) continue
            if (length(line) <= length(HD[hd + 1]) + 1) line = line c
          }
          sub(/\r$/, "", line)
          if (line == HD[hd + 1]) break
        }
      }
    }
    # i is on a "<" or ">" in a command frame.
    function redirect(c,   two) {
      two = ch(i + 1)
      if (two == "(") { add("$_STRIDE_SUBST_"); i++; push("c", ")"); return }   # also in @<(
      if (W[d] ~ /^[0-9]+$/) { W[d] = ""; N[d] = 0; H[d] = 0 }
      endword(d)
      if (c == "<" && two == "<") {
        if (ch(i + 2) == "<") { i += 2; R[d] = 1; return }
        i++; heredoc(); return
      }
      R[d] = 1
      if (two == ">" || two == "|" || two == "&") i++
    }
    BEGIN { RS = "\001"; s = "" }
    { s = s $0 }
    END {
      n = length(s)
      for (i = 0; i * 512 < n; i++) C[i] = substr(s, i * 512 + 1, 512)
      d = -1; nout = 0; bad = 0; hd = 0; hdn = 0
      push("c", "")
      for (i = 1; i <= n && !bad; i++) {
        c = ch(i); t = T[d]
        if (t == "q") {
          if (c == "\"") d--
          else if (c == "\\") { i++; if (i <= n && ch(i) != "\n") lit(ch(i)) }
          else if (c == "$") dollar(1)
          else if (c == "`") tick()
          else lit(c)
          continue
        }
        if (t == "p" || t == "a") {
          if (c == "\\") i++
          else if (c == "\"") push("q", "")
          else if (c == "$") dollar(0)
          else if (c == "`") tick()
          else if (c == "\047" && t == "p" && T[d - 1] != "q") single(0)
          else if (t == "p" && c == "}") d--
          else if (t == "a" && c == "(") DEPTH[d]++
          else if (t == "a" && c == ")") {
            if (DEPTH[d] > 0) DEPTH[d]--
            else if (ch(i + 1) == ")") { i++; d-- }
            else bad = 1                        # $( (a) ), not arithmetic
          }
          continue
        }
        if (c == "\\") { i++; if (i <= n && ch(i) != "\n") lit(ch(i)) }
        else if (c == " " || c == "\t" || c == "\r") endword(d)
        else if (c == "\n") { endline(d); bodies() }
        else if (c == "#" && !H[d]) {
          while (i < n && ch(i + 1) != "\n" && !(K[d] == "`" && ch(i + 1) == "`")) i++
        }
        else if (c == "\047") single(0)
        else if (c == "\"") { H[d] = 1; push("q", "") }
        else if (c == "$") dollar(0)
        else if (c == "`") tick()
        else if (c == "<" || c == ">") redirect(c)
        else if (c == "&" && ch(i + 1) == ">") { endword(d); i++; redirect(">") }
        else if (c == ";" || c == "&" || c == "|") endline(d)
        else if (c == "(") {
          if (!H[d] && L[d] == "" && ch(i + 1) == "(") { i++; push("a", "") }
          else if (W[d] ~ /=$/) { push("c", ")"); DROP[d] = 1 }   # array=(words)
          else { endline(d); push("c", ")") }
        }
        else if (c == ")") { endline(d); if (K[d] == ")") d-- }
        else add(c ~ /[A-Za-z0-9_\/:?#.,%+=@~{}!-]/ ? c : "_")
      }
      if (bad || d != 0) exit
      endline(0)
      for (i = 1; i <= nout; i++) print OUT[i]
    }
  ' 2>/dev/null || true
}

# (D473) Print the endpoint of a lifecycle call the shell WOULD issue from $1 but
# stride_route_command cannot route; print nothing otherwise. The caller refuses
# such a command before it is sent, because a completion that is sent but not
# routed skips after_doing and drops its diff with no error.
#
# The rules are the router's own: the normalised text goes through the same
# _stride_scan_stream, so a quoted payload, a heredoc body, an echo or a grep is
# no more a lifecycle call here than it is there. Only the lexing differs. This
# can refuse a command; it can never run a section or pick a task id.
stride_unrouted_lifecycle() {
  case "$1" in */api/tasks/*) : ;; *) return 0 ;; esac
  case "$1" in *curl*|*wget*) : ;; *) return 0 ;; esac
  case "$1" in *complete*|*mark_reviewed*|*claim*) : ;; *) return 0 ;; esac
  _ul_hit=$(printf '%s' "$1" | _stride_normal_command | _stride_scan_stream)
  printf '%s' "${_ul_hit%%:*}"
  return 0
}

# (D481) How many lifecycle calls (claim, complete or mark_reviewed) the shell
# would send for command $1, counted up to 2: prints 0, 1 or 2. The router reads
# one call per command, because _stride_scan_stream stops at its first hit, so a
# second call would be sent with its sections skipped and its diff lost. The
# caller refuses a count of 2 before anything is sent.
#
# The rules are the router's own, applied to the text _stride_normal_command
# prints: one line per simple command, so `;`, `&&`, `||`, `|` and a newline all
# separate calls, and a quoted payload, a heredoc body, an echo or a comment is
# not a call. Each line is scanned after the lines before it that held no call,
# so an assignment such as U=.../api/tasks/7/complete still reaches a later
# `curl $U` the way it does in the single scan. A loop is one call in the text.
# Text that does not parse prints nothing from the normaliser and counts 0. This
# can refuse a command; it can never run a section or pick a task id.
stride_lifecycle_call_count() {
  case "$1" in */api/tasks/*) : ;; *) printf '0'; return 0 ;; esac
  case "$1" in *curl*|*wget*) : ;; *) printf '0'; return 0 ;; esac
  case "$1" in *complete*|*mark_reviewed*|*claim*) : ;; *) printf '0'; return 0 ;; esac
  _lc_norm=$(printf '%s' "$1" | _stride_normal_command)
  _lc_ctx=""
  _lc_n=0
  while IFS= read -r _lc_line; do
    _lc_hit=$(printf '%s%s\n' "$_lc_ctx" "$_lc_line" | _stride_scan_stream)
    if [ -n "$_lc_hit" ]; then
      _lc_n=$((_lc_n + 1))
      [ "$_lc_n" -ge 2 ] && break
    else
      _lc_ctx="$_lc_ctx$_lc_line
"
    fi
  done <<< "$_lc_norm"
  printf '%s' "$_lc_n"
  return 0
}

# (D484) The payload file of the completion call in command $1, or nothing: the
# value of -d, --data, --data-binary, --data-ascii or --json (also bundled, as in
# -sSd, and joined, as in -d@f or --json=@f) when it names a file with @. Read
# from the text _stride_normal_command prints, so only a literal path survives;
# a path built from a variable or holding a space reads as no file. A relative
# path is joined to $2, the directory the command runs in.
stride_completion_payload_file() {
  _pf_norm=$(printf '%s' "$1" | _stride_normal_command)
  _pf_val=""
  while IFS= read -r _pf_line; do
    case "$_pf_line" in */api/tasks/*/complete*) : ;; *) continue ;; esac
    read -ra _pf_words <<< "$_pf_line"
    _pf_next=0
    for _pf_w in "${_pf_words[@]}"; do
      if [ "$_pf_next" = 1 ]; then _pf_val="$_pf_w"; break; fi
      case "$_pf_w" in
        -d|--data|--data-binary|--data-ascii|--json) _pf_next=1 ;;
        --data=*|--data-binary=*|--data-ascii=*|--json=*) _pf_val="${_pf_w#*=}"; break ;;
        -d?*) _pf_val="${_pf_w#-d}"; break ;;
        -[sSLkfvigN]*d) _pf_next=1 ;;
        -[sSLkfvigN]*d?*) _pf_val="${_pf_w#*d}"; break ;;
      esac
    done
    [ -n "$_pf_val" ] && break
  done <<< "$_pf_norm"
  case "$_pf_val" in @-|@) return 0 ;; @/*) printf '%s' "${_pf_val#@}" ;; @*) printf '%s/%s' "$2" "${_pf_val#@}" ;; esac
  return 0
}

# (D484) Print the fields of completion payload file $1 that the Stride server
# would refuse with a 422, joined by ", ", or nothing when it would accept them.
# A refused completion has already run after_doing, whose project section often
# commits, so the caller refuses such a payload before anything runs. The lists
# are the server's: CompletionValidation.skip_reasons/0 for an explorer_result
# or reviewer_result that was not dispatched, WorkflowSteps.skip_reason_codes/0
# for a workflow_steps reason_code. Only field paths the program builds itself
# are printed, never a value from the payload.
STRIDE_SKIP_REASONS='["no_subagent_support","small_task_0_1_key_files","trivial_change_docs_only","self_reported_exploration","self_reported_review"]'
STRIDE_STEP_REASON_CODES='["decision_matrix_skip","ran_inline","hook_body_empty","subsumed_by_task_spec","folded_into_prior_step","matrix_deviation"]'
# (D600) At most 200 code points, cut back to the end of the last whole word (a
# run with no space, tab, CR or LF): half a secret would pass the server's
# redaction. Empty when the first word is longer than that.
STRIDE_JQ_WORD_CUT='def word_cut: if length > 200 then (if (.[200:201] | test("^[ \t\r\n]")) then .[0:200] else (.[0:200] | sub("[^ \t\r\n]+$"; "")) end | sub("[ \t\r\n]+$"; "")) else . end;'
stride_completion_payload_problems() {
  if ! jq -e 'type == "object"' "$1" >/dev/null 2>&1; then
    printf 'the payload (not a JSON object)'
    return 0
  fi
  jq -r --argjson skip "$STRIDE_SKIP_REASONS" --argjson codes "$STRIDE_STEP_REASON_CODES" '
    def skipped($f):
      if (.[$f] | type) == "object" and .[$f].dispatched == false
         and (.[$f].reason as $r | $skip | index([$r]) | not)
      then "\($f).reason" else empty end;
    def int: type == "number" and . == floor;
    [ skipped("explorer_result"),
      skipped("reviewer_result"),
      ( if .workflow_steps == null then empty
        elif (.workflow_steps | type) != "array" then "workflow_steps (not a list)"
        else .workflow_steps | to_entries[] | .key as $i | .value |
          if type != "object" or (.name | type) != "string" then "workflow_steps[\($i)].name"
          elif .dispatched == true then
            (if (.duration_ms | int) then empty else "workflow_steps[\($i)].duration_ms" end)
          elif .dispatched == false then
            (if (.reason | type) == "string" then empty else "workflow_steps[\($i)].reason" end)
          else "workflow_steps[\($i)].dispatched" end,
          (if type == "object" and .reason_code != null
              and (.reason_code as $c | $codes | index([$c]) | not)
           then "workflow_steps[\($i)].reason_code" else empty end)
        end )
    ] | join(", ")' "$1" 2>/dev/null
  return 0
}

# (D127) Resolve the authoritative task id for the CURRENT completion from the
# /complete or /mark_reviewed URL in the command, independent of the env cache.
# Those URLs always carry /api/tasks/<id>/<action>, so the changed_files upload
# targets the task the agent is actually completing even when a hidden claim
# response left a STALE TASK_ID in the env cache — the confirmed empty-
# changed_files root cause (G321/D126: the diff was PUT to the previous task).
# Returns empty when the command carries no such URL (e.g. the claim path, whose
# URL has no id); callers fall back to the env-cache TASK_ID in that case.
# (D220) Shares the ONE parser with routing, so an id can never be scraped out
# of a command that did not actually issue the request — the `echo` that drove a
# live changed_files PUT against task 999999999 went through this path. The
# published globals are saved and restored so callers see no side effect.
task_id_from_command() {
  local _sv_ep="$STRIDE_ROUTE_ENDPOINT" _sv_hk="$STRIDE_ROUTE_HOOK" \
        _sv_id="$STRIDE_ROUTE_TASK_ID" _out
  stride_route_command "" "$1"
  _out="$STRIDE_ROUTE_TASK_ID"
  STRIDE_ROUTE_ENDPOINT="$_sv_ep"; STRIDE_ROUTE_HOOK="$_sv_hk"
  STRIDE_ROUTE_TASK_ID="$_sv_id"
  printf '%s' "$_out"
}

# (D226) Per-task base-ref records.
#
# `.stride-env-cache` is ONE file for the whole repo, keyed by nothing, and
# every claim rewrites the shared TASK_BASE_REF. A NESTED claim therefore
# replaces the outer task's diff anchor with the inner task's — and dispatcher
# mode makes that routine rather than exotic, because a task whose work is to
# dispatch runners necessarily claims inside its own window. Observed: W2066
# claimed at b5737c98, dispatched runners for W2072/W2073, and completed with
# W2073's base — uploading W2073's two files onto W2066 with HTTP 200 and no
# error anywhere.
#
# The anchor is therefore recorded per task id as well as in the shared key,
# and those records are PRESERVED across later claims, so an outer task keeps
# its own base at any nesting depth (depth is not bounded by anything today).
# A flat `TASK_BASE_REF_<id>` line keeps this inside the existing cache on
# purpose: a new dotfile would need a `.gitignore` entry in every consuming
# project, which the plugin cannot add on the user's behalf.
# (D288) Drop every record whose key is exactly $1 from the env cache, on
# stdout. This replaces `grep -v "^KEY="` at the record-writer sites, and the
# reason is the whole of D288: those writers pipe the filter's stdout straight
# into write_env_cache, so a grep that declines to read the cache commits
# whatever little it did emit. That is not hypothetical - measured here, on a
# cache holding one byte >= 0x80:
#
#   /usr/bin/grep (BSD 2.6.0-FreeBSD)  LC_ALL=C and en_US.UTF-8   keeps every
#                                      line, invalid byte survives - SAFE
#   ugrep 7.8.4 with -I                emits NOTHING, exit 1      - every
#                                      unrelated record silently lost
#   ugrep 7.8.4 default                prints "Binary file <path> matches" on
#                                      STDOUT at exit 0 - the cache is replaced
#                                      by that notice plus the new record, and
#                                      the cache's own path is embedded in it
#
# Locale made no difference in any row, which is why LC_ALL=C is not the remedy
# (D288 pitfall 1). `grep -a` is not POSIX and would need cross-host evidence
# this task does not have (pitfall 2). awk has no binary-input refusal at all,
# is POSIX, and is already how the claim block computes its own preserved set -
# so the fix is to stop asking grep. GNU grep on Linux remains unmeasured; with
# grep out of this path that is no longer load-bearing here.
#
# A literal prefix comparison, not a regex, so a key never has to be escaped.
# (It was also NOT quote-aware at first, on the theory that a byte-for-byte
# swap for the grep was the conservative choice. Round 3 showed that theory was
# wrong - see the note above the filter itself - so it is quote-aware now.)
#
# REGEX-FREE ON PURPOSE, and this is the sharp edge of the whole fix. awk is
# immune to grep's binary refusal; awk's REGEX engine is not immune to the same
# byte. Measured on the same cache:
#
#   awk '/^AGENT_NAME=/ {next} {print}'    LC_ALL=C          rc 0, 2 lines
#   awk '/^AGENT_NAME=/ {next} {print}'    LC_ALL=en_US.UTF-8 rc 2, NOTHING,
#                                          "awk: towc: multibyte conversion
#                                          failure" - and the ambient locale on
#                                          a developer machine is a UTF-8 one
#   awk 'substr($0,1,11) != "AGENT_NAME="' both locales      rc 0, 2 lines
#
# So swapping grep for a REGEX awk would have moved the defect rather than
# fixed it: same silent-empty stdout, same exit-code-swallowing `|| true`, new
# tool. No cache filter below matches a regex against $0 or against a value;
# matching is index/substr on the ASCII key before the first "=". A regex on an
# already-EXTRACTED key is safe and two filters elsewhere legitimately use one
# (the family test in cache_window_record_lines, and the loader charset gate) -
# it is the subject of the match that has to be clean, not the tool.
# LC_ALL=C would also make awk byte-oriented, and is deliberately NOT used:
# D288 pitfall 1 rules it out, and index/substr needs no locale assumption at
# all, which is the stronger property.
drop_cache_key() {
  local _k="${1:-}"
  [ -n "$_k" ] || { cat "$ENV_CACHE" 2>/dev/null || true; return 0; }
  # (D288) Absent cache: a clean empty result. Present-but-unreadable: awk
  # exits non-zero and that status PROPAGATES, exactly as in the two filters
  # below. The `|| true` this used to end in made those two cases identical,
  # and the count gate could not tell them apart either.
  [ -f "$ENV_CACHE" ] || return 0
  # (D288 r3) QUOTE-AWARE, and this is a deliberate semantic change rather than
  # the byte-for-byte grep swap the first pass aimed at. The grep was line
  # oriented; the shape gate downstream is not. A value is attacker-authored
  # free-form text (TASK_DESCRIPTION and GOAL_DESCRIPTION are allow-listed and
  # land multi-line), so a description whose LAST line began with this key had
  # that line - the one carrying the value's closing quote - deleted from the
  # middle of a well-formed cache, and the torn stream was then refused by the
  # gate. A crafted description could therefore suppress a legitimate write.
  # Matching only OUTSIDE quotes, and dropping the record's whole span, makes
  # this filter agree with the gate about what a record is. It also fixes the
  # older, quieter half of the same bug: the grep silently deleted any INTERIOR
  # value line that happened to start with the key.
  awk -v k="$_k" -v q="'" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; drop = 0 }
    {
      if (!inq) { drop = (substr($0, 1, length(k) + 1) == k "=") }
      scan($0)
      if (!drop) print
    }
    END { if (inq) exit 1 }
  ' "$ENV_CACHE" 2>/dev/null
}

# (D288) The key of a cache line, or "" when the line does not begin one.
# Walks only the ASCII run before the first "=", so an invalid byte in the
# VALUE is never inspected. Shared, as awk text, by every filter below - the
# alternative was four copies that could drift.
CACHE_KEY_AWK_FNS='
function key_of(s,   p, i, c) {
  p = index(s, "=")
  if (p < 2) return ""
  for (i = 1; i < p; i++) {
    c = substr(s, i, 1)
    if (index("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_", c) == 0) return ""
  }
  if (index("0123456789", substr(s, 1, 1)) > 0) return ""
  return substr(s, 1, p - 1)
}
function has_prefix(k, pfx) { return (k != "" && substr(k, 1, length(pfx)) == pfx) }
'

# (D288) The per-window records a claim rebuilds from scratch. Exactly the set
# the grep -v it replaces named, one test per pattern, in the same order.
#
# NO `|| true`. The caller MUST be able to tell "the filter ran and this cache
# genuinely holds nothing else" from "the filter could not read the cache" -
# swallowing the status collapses those into an empty string at exit 0, which
# is precisely the shape D288 exists to remove. Moving the defect from grep to
# awk would have been no fix at all.
# TRUSTED/OWNER/UNPROVEN stay spelled out even though the generic
# TASK_BASE_REF_ test already covers them, exactly as the grep spelled them.
drop_task_window_records() {
  # (D288) An ABSENT cache is an empty starting point, not a failure to read
  # one — a fresh checkout has no cache, and treating that as "the filter could
  # not read it" would make the caller skip a rebuild it must perform. Only a
  # cache that EXISTS and could not be filtered propagates a failure.
  [ -f "$ENV_CACHE" ] || return 0
  # (D288 r3) Quote-aware, for the reason set out above drop_cache_key: a
  # crafted description whose last line began with one of these keys otherwise
  # tore the closing quote off a well-formed cache and got the rebuild refused.
  awk -v q="'" "$CACHE_KEY_AWK_FNS"'
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; drop = 0 }
    {
      if (!inq) {
        k = key_of($0)
        if (k == "TASK_BASE_REF") { drop = 1 }
        else if (k == "TASK_BASE_REF_TRUSTED") { drop = 1 }
        else if (k == "TASK_BASE_REF_OWNER") { drop = 1 }
        else if (k == "TASK_BASE_REF_UNPROVEN") { drop = 1 }
        else if (has_prefix(k, "TASK_BASE_REF_")) { drop = 1 }
        else if (has_prefix(k, "TASK_HEAD_REF_")) { drop = 1 }
        else if (has_prefix(k, "TASK_OWNED_")) { drop = 1 }
        else if (has_prefix(k, "TASK_BASE_AT_")) { drop = 1 }
        else if (has_prefix(k, "TASK_NARROWED_")) { drop = 1 }
        else { drop = 0 }
      }
      scan($0)
      if (!drop) print
    }
    END { if (inq) exit 1 }
  ' "$ENV_CACHE" 2>/dev/null
}

# (D288) The narrower set the claim block's fallback drops - the four shared
# base-ref records only, leaving every per-task window record in place. Status
# propagated for the same reason as above, and it matters more here: the
# caller DELETES the cache when this comes back empty.
drop_shared_base_records() {
  # (D288) An ABSENT cache is an empty starting point, not a failure to read
  # one — a fresh checkout has no cache, and treating that as "the filter could
  # not read it" would make the caller skip a rebuild it must perform. Only a
  # cache that EXISTS and could not be filtered propagates a failure.
  [ -f "$ENV_CACHE" ] || return 0
  # (D288 r3) Quote-aware, for the reason set out above drop_cache_key: a
  # crafted description whose last line began with one of these keys otherwise
  # tore the closing quote off a well-formed cache and got the rebuild refused.
  awk -v q="'" "$CACHE_KEY_AWK_FNS"'
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; drop = 0 }
    {
      if (!inq) {
        k = key_of($0)
        if (k == "TASK_BASE_REF") { drop = 1 }
        else if (k == "TASK_BASE_REF_TRUSTED") { drop = 1 }
        else if (k == "TASK_BASE_REF_OWNER") { drop = 1 }
        else if (k == "TASK_BASE_REF_UNPROVEN") { drop = 1 }
        else { drop = 0 }
      }
      scan($0)
      if (!drop) print
    }
    END { if (inq) exit 1 }
  ' "$ENV_CACHE" 2>/dev/null
}

# (D226) Every write of the env cache goes through here, so no reader can ever
# observe a half-written file. Three sites used to truncate in place — and a
# reader mid-write is not hypothetical, because parallel dispatched runners
# genuinely claim concurrently.
#
# The temp file lives in `.stride/`, not beside the cache: `.stride/` is
# already hard-excluded from capture_changed_files AND from typical project
# gitignores, whereas `.stride-env-cache.aB3xY9` matches neither, so a process
# killed between create and rename would otherwise leave a stray file that
# lands in the NEXT task's uploaded diff and gets swept into a commit by any
# `after_doing` running `git add -A`. Budget kills are documented reality here
# (D229), so that window is real. Same filesystem either way, so `mv` remains
# a rename(2).
#
# On any failure the PREVIOUS cache survives intact — never truncated, never
# absent. Reads the new content from stdin.
write_env_cache() {
  local _tmp _floor=0 _prev=0 _staged=0
  # (D288) --preserve-from-cache asks the sink to refuse a write that would
  # drop records the caller never meant to drop. Opt-in, because only the
  # single-key record writers have the "output is the previous cache minus at
  # most one record" invariant; the rebuild sites legitimately shrink the cache
  # (window eviction, the claim block's preserved-only fallback) and must not
  # be held to it.
  if [ "${1:-}" = "--preserve-from-cache" ]; then
    _floor=1
    shift
  fi
  _tmp=$(stride_dir_make && mktemp "$PROJECT_DIR/.stride/env-cache.XXXXXX" 2>/dev/null || printf '')
  if [ -z "$_tmp" ]; then
    cat > /dev/null 2>&1 || true
    if ! stride_dir_ok; then
      printf 'stride-hook: .stride is a link or not a folder, so it is not used and nothing is recorded\n' >&2
    fi
    printf 'stride-hook: could not stage an env-cache write; keeping the previous cache\n' >&2
    return 1
  fi
  # `cat`'s status is checked, not discarded: a write error after partial
  # output (ENOSPC, EIO) would otherwise leave a truncated temp that the
  # rename then commits OVER a good cache — turning "keep the previous cache
  # on failure" into exactly the corruption it promises to prevent.
  if ! cat > "$_tmp" 2>/dev/null; then
    rm -f "$_tmp" 2>/dev/null || true
    printf 'stride-hook: could not stage an env-cache write; keeping the previous cache\n' >&2
    return 1
  fi
  # (D288) Shape gate, unconditional, and the half that catches the failure the
  # task did not anticipate. A grep that declines to read the cache may not go
  # quiet: ugrep's default prints "Binary file <path> matches" to STDOUT and
  # exits 0, so an emptiness test - the remedy D288 was filed proposing - passes
  # it straight through and commits a "cache" that is one line of English prose
  # plus the new record. Every top-level line of a real cache is KEY=..., and a
  # value can only contribute lines while the scanner is INSIDE its quotes, so
  # a top-level line that is not a record did not come from the cache. Blank
  # lines are allowed: they carry nothing and no notice looks like one.
  #
  # Not steerable by cache content (D288 security consideration 2): every value
  # is sq_escape'd, so an attacker-authored title lands inside single quotes,
  # where this check does not look. Unbalanced quotes at EOF mean the stream is
  # truncated or was never a cache; refusing keeps the previous file, which is
  # the direction the PowerShell twin already fails in.
  if ! awk -v q="'" "$CACHE_KEY_AWK_FNS"'
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0 }
    {
      if (!inq && $0 != "" && key_of($0) == "") exit 1
      scan($0)
    }
    END { if (inq) exit 1 }
  ' "$_tmp" 2>/dev/null; then
    rm -f "$_tmp" 2>/dev/null || true
    printf 'stride-hook: REFUSING an env-cache write that is not shaped like a cache; keeping the previous cache (%s) - remove that file to recover\n' \
      "$ENV_CACHE" >&2
    return 1
  fi
  # (D288) Count gate, opt-in. A single-key record writer removes at most one
  # record and adds one back, so a result holding fewer than (previous - 1)
  # records means the filter ahead of it dropped records nobody asked it to.
  # Counted quote-aware, so a multi-line value counts once - the live cache
  # really does carry those, since TASK_DESCRIPTION is a whole paragraph.
  if [ "$_floor" = 1 ] && [ -s "$ENV_CACHE" ]; then
    _prev=$(count_cache_records "$ENV_CACHE")
    _staged=$(count_cache_records "$_tmp")
    # (D288) Refuse when the gate cannot JUDGE, not only when it judges
    # against. A cache that exists but cannot be READ - root-owned, mode 000,
    # an ACL, or unlinked mid-run - makes the filter ahead of this return
    # nothing AND makes this count come back empty, and `[ -s ]` is satisfied
    # by stat alone while `mv` still succeeds into a writable directory. An
    # abstention here therefore committed the one-record cache the filter had
    # produced, silently, at exit 0: the exact shape this gate exists to close,
    # surviving at the one site the first fix did not reach. This strands no
    # legacy cache. Since r3 the filters are quote-aware and EXIT 1 on an
    # unbalanced cache rather than passing it through, so a record write bails
    # at its own source check and never arrives here; a rebuild site routes the
    # same failure into _rebuild_ok. Either way the previous cache stands.
    if [ -z "$_prev" ] || [ -z "$_staged" ]; then
      rm -f "$_tmp" 2>/dev/null || true
      printf 'stride-hook: REFUSING an env-cache write whose record counts could not be established; keeping the previous cache (%s)\n' \
        "$ENV_CACHE" >&2
      return 1
    fi
    if [ "$_prev" -gt 0 ] && [ "$_staged" -lt $((_prev - 1)) ]; then
      rm -f "$_tmp" 2>/dev/null || true
      printf 'stride-hook: REFUSING an env-cache write that would drop %s of %s records; keeping the previous cache\n' \
        "$((_prev - _staged))" "$_prev" >&2
      return 1
    fi
  fi
  if ! stride_state_commit "$_tmp" "$ENV_CACHE"; then
    rm -f "$_tmp" 2>/dev/null || true
    printf 'stride-hook: could not commit an env-cache write; keeping the previous cache\n' >&2
    return 1
  fi
  return 0
}

# (D288) Quote-aware count of records in a cache file. A record starts only on
# a line the scanner reaches outside quotes; continuation lines of a multi-line
# value belong to the record that opened them. Prints nothing on a parse
# failure (EOF inside a value), which the caller reads as "do not judge".
count_cache_records() {
  awk -v q="'" "$CACHE_KEY_AWK_FNS"'
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; n = 0 }
    { if (!inq && key_of($0) != "") n++; scan($0) }
    END { if (inq) exit 1; print n }
  ' "${1:-}" 2>/dev/null || printf ''
}

# The per-task keys share a namespace with TASK_BASE_REF_TRUSTED and
# TASK_BASE_REF_OWNER, so an id sanitizing to either would emit a record line
# that sets the trust flag or the owner from server data. Ids are integers, so
# this is theoretical — and it costs two lines to keep it that way.
# (D269) The ONE place a per-task record key is built, for all five families.
#
# They were five byte-identical copies differing only in a prefix string, and
# that duplication had already bitten: D269's own text and pitfall say the
# sanitizer is shared by THREE families and that any fix "must apply to all
# THREE identically" — written before D273 added TASK_BASE_AT_ and
# TASK_NARROWED_. A fix applied to the three the task names would have left two
# families colliding. Folding them into one function makes "identically" true
# by construction instead of by five copies staying in sync.
#
# THE INVARIANT: a task id is an integer. Not an assumption — the API documents
# the response `id` as an integer (docs/api/get_tasks.md, get_tasks_id.md) and
# the schema has no @primary_key override, so Ecto's default integer primary key
# applies. This function ENFORCES that rather than restating it: a non-integer
# id yields NO key, so no per-task record is written for it and the caller
# degrades to the shared-base path exactly as it does for a reserved word.
#
# Why enforcement lives here and not only at the parse boundary: this is the
# single choke point every family goes through, so one guard covers every entry
# path — the /complete URL, the claim response, and the env-cache fallback —
# including any added later. The URL parse already validates digits-only for
# the same reason (D127, "only a NUMERIC id is authoritative"); this makes the
# codebase consistent rather than introducing a new rule.
#
# What it fixes: `tr -c 'A-Za-z0-9_' '_'` is NOT injective, so two ids differing
# only in punctuation collapsed to one key — `42-x` and `42.x` both became
# suffix `42_x` and SHARED their base/head/owned records, letting one task's
# completion consume or reset another's attribution state. Digits cannot
# collide under that mapping, so refusing non-integers removes the collision
# rather than re-encoding around it.
#
# The reserved-word guard is kept even though a digits-only id can no longer
# produce TRUSTED/OWNER/UNPROVEN: it costs nothing, and it is what keeps this
# safe if the id rule is ever widened. Order matters — sanitize, then reject.
task_record_key() { # $1 = family prefix (with trailing _), $2 = task id
  local _s
  case "${2:-}" in
    "" | *[!0-9]*) return 0 ;;
  esac
  _s=$(printf '%s' "$2" | tr -c 'A-Za-z0-9_' '_')
  case "$_s" in
    "" | TRUSTED | OWNER | UNPROVEN) return 0 ;;
  esac
  printf '%s%s' "$1" "$_s"
}

task_base_ref_key() { task_record_key 'TASK_BASE_REF_' "${1:-}"; }

# Prints the base recorded by the given task's OWN claim, or empty when none
# is on record (an older cache, or a claim whose response never parsed).
task_base_ref_for() {
  local _k _v
  [ -n "${1:-}" ] || return 0
  _k=$(task_base_ref_key "$1")
  _v="${!_k:-}"
  printf '%s' "$_v"
}

# (D236) Per-task completion HEAD. The base records D226 added say where each
# task STARTED; attributing commits also needs to know where each nested task
# ENDED, and nothing recorded that. Without an end marker a base alone cannot
# separate a nested task's commits from the outer task's own later ones — every
# commit after the nested claim is a descendant of that claim's base, including
# the outer task's.
task_head_ref_key() { task_record_key 'TASK_HEAD_REF_' "${1:-}"; }

task_head_ref_for() {
  local _k _v
  [ -n "${1:-}" ] || return 0
  _k=$(task_head_ref_key "$1")
  _v="${!_k:-}"
  printf '%s' "$_v"
}

# (D236) Stamp the completing task's HEAD so a later OUTER completion can tell
# where this task's commits stop. Best-effort and never fatal: a missing record
# only means the outer task falls back to its own base, which is exactly
# today's behaviour.
record_task_head_ref() {
  local _tid="${1:-}" _key _head
  [ -n "$_tid" ] || return 0
  _key=$(task_head_ref_key "$_tid")
  [ -n "$_key" ] || return 0
  # (D268) A head without its base partner is a half-bounded window no reader
  # can use — attribution requires BOTH ends, and the per-window selector
  # drops orphans at the next claim anyway. Writing it (e.g. on the refused
  # completion of an evicted task) only re-creates transiently the exact shape
  # the D268 policy declares impossible, so skip it when no base record exists.
  [ -n "$(task_base_ref_for "$_tid")" ] || return 0
  _head=$( (cd "$PROJECT_DIR" 2>/dev/null && git rev-parse HEAD 2>/dev/null) || printf '')
  [ -n "$_head" ] || return 0
  # (D288 r3) Capture the filter FIRST and consume its status here. Inside a
  # brace-group pipeline the filter's exit code is invisible, which left the
  # sink's count gate as the only thing standing between an unreadable cache
  # and a one-record cache committed over a populated one — and that gate works
  # only because awk happens to treat an unopenable input as fatal. Checking
  # here does not depend on that.
  local _body
  # The bail is diagnosed, not silent. Bailing here skips write_env_cache
  # entirely, so the sink gates' messages are unreachable from this site and a
  # refusal would otherwise produce no stderr at all - which is the failure
  # mode this whole defect is about, in miniature.
  _body=$(drop_cache_key "$_key") || {
    printf 'stride-hook: could not filter the env cache for %s; keeping the previous cache (%s)\n' \
      "$_key" "$ENV_CACHE" >&2
    return 0
  }
  {
    [ -n "$_body" ] && printf '%s\n' "$_body"
    printf "%s='%s'\n" "$_key" "$_head"
  } | write_env_cache --preserve-from-cache || true
  return 0
}

# (D255) Per-task owned-commit record: the commits this task's OWN after_doing
# command loop authored (H0..H1 around the loop). ADDITIVE signal — absence,
# emptiness, or OVERFLOW all degrade to the D244 window/purity fallback.
task_owned_key() { task_record_key 'TASK_OWNED_' "${1:-}"; }

# Prints the recorded owned set for the given task id. Return status is the
# presence signal: 0 = a record EXISTS (value may legitimately be empty),
# 1 = no record. Reads the CACHE FILE, not the environment, so absent-vs-empty
# is decidable and an exported variable cannot forge a record.
# (D273) Read a per-task record from the cache FILE, accepting ONLY a
# well-formed KEY='value' line.
#
# (D287) It is NOT the only file-reading path, and the sentence that used to
# claim so here — "every file-reading per-task lookup goes through here" — was
# false when written and is what let the gap below go unnoticed. The four window
# readers (dead_open_window_ids, select_kept_window_records,
# another_open_window_exists, attributed_commit_ranges) read the BASE_REF,
# HEAD_REF and OWNED families line by line and never route through this
# function, so this shape check never covered them. They are now quote-aware at
# their own source — see cache_record_start_lines — which closes the same class
# one step earlier, before a candidate line is ever matched. Both guards stand:
# this one proves a single record well-formed, that one decides which lines are
# records at all.
#
# The shape check is a security boundary, not tidiness. A server-supplied hook
# env VALUE may legitimately contain newlines — TASK_DESCRIPTION routinely does
# — and extract_hook_env's @sh quoting preserves them, so apply_env_lines
# writes a value spanning several PHYSICAL lines. A line-oriented reader then
# reads a continuation line as a record of its own, which turns a value on an
# ALLOWED key into a forged record on a fenced one: `"b\nTASK_NARROWED_200=yes"`
# plants a line that outranks the one this client wrote and steers a retry into
# NARROWING — the under-report direction, reached past a fence that only
# filters keys. Demanding the full quoted shape closes it at the reader, where
# it is provable rather than probable: @sh escapes any single quote in the
# injected text as '\'', so a forged continuation can never present as
# KEY='value'.
#
# What the readers give up in exchange, stated exactly rather than generously:
# sq_escape renders an embedded quote as '\'' too, so a LEGITIMATE record whose
# value contained one would also fail this shape and read as absent. That is
# survivable only because all three families this reader serves carry
# constrained values — `yes`/`no`, epoch digits, and hex SHAs or the OVERFLOW
# sentinel — none of which can contain a quote. It is not a property of
# sq_escape, and a future family with free-form values must not be routed here
# without revisiting it. The failure direction is safe either way: an
# unreadable record degrades to the wide path.
read_task_record() { # $1 = full key
  local _key="${1:-}" _line
  [ -n "$_key" ] || return 1
  # (D288) awk, not grep, and the read side needed this as much as the write
  # side did. Under ugrep's default refusal this grep does not return nothing -
  # it returns "Binary file <path> matches" on stdout at exit 0. That line has
  # no "=", so the strips below are all no-ops and the function hands the
  # English diagnostic back to its callers AS the record's value, which then
  # reaches attribution and gets re-written into the cache sq_escape'd. The
  # shape is checked explicitly here rather than trusted from an anchored
  # pattern: starts with KEY=', ends with ', and no quote in between.
  _line=$(awk -v k="$_key" -v q="'" '
    {
      pfx = k "=" q
      if (length($0) < length(pfx) + 1) next
      if (substr($0, 1, length(pfx)) != pfx) next
      if (substr($0, length($0), 1) != q) next
      body = substr($0, length(pfx) + 1, length($0) - length(pfx) - 1)
      if (index(body, q) > 0) next
      found = 1
      last = body
    }
    END { if (found) print last }
  ' "$ENV_CACHE" 2>/dev/null || true)
  [ -n "$_line" ] || return 1
  printf '%s' "$_line"
  return 0
}

task_owned_for() {
  local _key
  _key=$(task_owned_key "${1:-}")
  [ -n "$_key" ] || return 1
  read_task_record "$_key"
}

# (D255) Best-effort, never fatal — a missing record only means fallback.
record_task_owned() {
  local _tid="${1:-}" _val="${2:-}" _key
  [ -n "$_tid" ] || return 0
  _key=$(task_owned_key "$_tid")
  [ -n "$_key" ] || return 0
  # (D268) Same orphan guard as record_task_head_ref. Attribution consumes
  # owned records only for a window with BOTH base and head; the one reader
  # that does not require the pair is the before_review self-heal retry, which
  # on a legacy pre-D226 cache (shared base, no per-task record) now falls
  # back from owned-set narrowing to the purity heuristic — an accepted,
  # transitional, safe-direction delta (over-collect, never under-report).
  [ -n "$(task_base_ref_for "$_tid")" ] || return 0
  # (D288 r3) Filter status consumed here, not left to the sink — see
  # record_task_head_ref.
  local _body
  # The bail is diagnosed, not silent. Bailing here skips write_env_cache
  # entirely, so the sink gates' messages are unreachable from this site and a
  # refusal would otherwise produce no stderr at all - which is the failure
  # mode this whole defect is about, in miniature.
  _body=$(drop_cache_key "$_key") || {
    printf 'stride-hook: could not filter the env cache for %s; keeping the previous cache (%s)\n' \
      "$_key" "$ENV_CACHE" >&2
    return 0
  }
  {
    [ -n "$_body" ] && printf '%s\n' "$_body"
    printf "%s=%s\n" "$_key" "$(sq_escape "$_val")"
  } | write_env_cache --preserve-from-cache || true
  return 0
}

# (D287) Emit the cache's record-START lines, and only those.
#
# THE PROBLEM THIS SOLVES. Four window readers are LINE-oriented: each greps
# $ENV_CACHE for a record-family prefix one physical line at a time —
# dead_open_window_ids, select_kept_window_records, another_open_window_exists
# and attributed_commit_ranges.
#
# A FIFTH SITE reads the same prefixes the same way and is deliberately NOT
# converted: the `_preserved` grep -v in finalize_before_doing, and its twin on
# the claim path. Those are exclusion-only, so they cannot PROMOTE a planted line
# — but they can splice an interior line out of the middle of a legitimate
# multi-line TASK_TITLE or TASK_DESCRIPTION that happens to begin with one of
# these prefixes, corrupting that value rather than forging a record. Different
# defect, different direction, out of this one's scope; recorded here so the next
# reader does not take the list of four as exhaustive. It is not.
# A value on an ALLOWED hook-env key can carry a newline — extract_hook_env's
# `@sh` escapes quotes but preserves newlines, and apply_env_lines deliberately
# does not flatten, because `source` reassembles a quoted value across one. So a
# task title of the form
#
#     Fix<LF>TASK_BASE_REF_99='<sha>'<LF>end
#
# lands in the cache as three physical lines with a bare, record-SHAPED line in
# the middle of a quoted value. Sourcing that cache is safe — `source` is
# quote-aware and hands the whole thing back as one TASK_TITLE. Grepping it is
# not: the interior line matches, select_kept_window_records keeps it, and the
# rebuilt cache then writes it out as a STANDALONE record. After that rebuild it
# is a genuine record — D273's `^KEY='[^']*'$` shape check in read_task_record no
# longer applies, because the line is no longer a continuation — and
# task_base_ref_for reads the forged value straight from the environment. The
# result is a forged snapshot base or head/owned record for another task: the
# D226/D268/D273 commit-attribution property defeated through a fence that
# filters KEYS only (D275) while the VALUE channel stayed open.
#
# THE FIX is to decide what a record IS before matching one. A line begins a
# record only when the scanner is OUTSIDE a quoted value; anywhere else it is
# continuation text, whatever it looks like.
#
# The quote/escape state machine is `scan()`, byte-identical to the one in
# apply_env_lines. Stated plainly because the first version of this comment
# claimed it was "one idiom, three call sites", which it is not: awk has no
# include, so this is a COPY. That is a real cost — a fix to the state machine
# has to land in every copy — and it is accepted here rather than hidden,
# because the alternative on offer was a second, differently-worded scanner,
# which is the thing that actually goes wrong.
#
# (D288) The count was four, then six, and is now ELEVEN: D288 added five more
# — the shape gate and count_cache_records in its first pass, and the three
# quote-aware cache filters in its third. This comment used to name the number
# and instruct "change all six", which had quietly become a trap that would
# have left five sites behind. Do not trust a number written here: COUNT them,
# with `grep -c '^ *function scan(s,'`, anchored so it does not match this
# sentence. The right fix is to fold scan() into CACHE_KEY_AWK_FNS, which
# already exists to stop exactly this drift and which five of these copies sit
# immediately after loading — deliberately left as a separate change rather
# than folded into a defect about grep, and named here so it is not lost.
#
# This is the property stride-hook.ps1 has carried since D280 via
# Split-EnvCacheRecord, which groups physical lines into records before any regex
# runs; bash had no equivalent, so this is an executor divergence closed, not a
# new invention.
#
# FAILS CLOSED, and the buffering is what makes that true. Matches accumulate in
# out[] and are printed only from END, so an unterminated quote at EOF exits
# non-zero having printed NOTHING — a streaming `print` would have emitted every
# match before reaching the broken quote, which is fail-OPEN wearing a check.
#
# EMPTY OUTPUT IS NOT THE WHOLE CONTRACT: the STATUS is, and the two callers of
# this function want opposite things from it. The three pure READERS take the
# empty and degrade safely — the sweep proves nothing dead, the predicate reports
# no other open window, the attribution loop attributes no window, all of which
# make a task OVER-report its commits, the recoverable half of the D244/D274
# trade. select_kept_window_records is not a pure reader: its output is written
# BACK, so for it an empty set is not a safe degrade but an erasure, and it
# propagates the failure instead so its callers skip the rebuild entirely. An
# earlier version of this comment claimed all four callers behave "exactly as
# they do for an empty cache" and treated that as uniformly safe; that was wrong
# in the one case that writes, which is the case that matters.
cache_record_start_lines() {
  [ -f "$ENV_CACHE" ] || return 0
  awk -v q="'" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; n = 0 }
    { if (!inq && index($0, "=") > 1) { n++; out[n] = $0 } scan($0) }
    END { if (inq) exit 1; for (i = 1; i <= n; i++) print out[i] }
  ' "$ENV_CACHE" 2>/dev/null || {
    # (D287 r2) The status is the caller's to act on, so it is returned rather
    # than swallowed. Without this, "the cache does not parse" and "the cache
    # holds no records" are the same empty string — and they demand OPPOSITE
    # handling at the one caller that writes its output back. The stderr line
    # follows write_env_cache's convention: this file already tells an operator
    # when it degrades, and a silent degrade here is the expensive kind to
    # diagnose because every symptom appears one claim later.
    printf 'stride-hook: env cache could not be read (unterminated quote, or awk unavailable); no window records read\n' >&2
    return 1
  }
}

# (D287 r2) Emit only WELL-FORMED per-task window records: a numeric id and the
# canonical `KEY='value'` shape read_task_record (D273) already demands.
#
# WHY A SHAPE GATE ON TOP OF THE QUOTE-AWARENESS. Making the readers quote-aware
# stops a NEW planted line from being promoted, but it does nothing about a line
# a pre-D287 hook ALREADY promoted — and the strongest payload is the unquoted
# one. A title of the form `Fix<LF>TASK_BASE_REF_<victim>=<40 hex><LF>end` plants
# an interior line with zero quote toggles; once an old hook promoted it, it sits
# in the cache as a standalone, well-formed-looking, UNQUOTED assignment that the
# quote scanner has no reason to reject. The selector would carry it forward at
# every claim — D274 pins open windows outright, and a base with no head is an
# open window — so it would outlive the fix indefinitely.
#
# Every record this file actually writes goes through sq_escape or jq `@sh`, so
# it is always `KEY='...'`, and every id goes through task_record_key, which
# rejects a non-numeric one. The promoted residue passes neither test. Raised by
# the security review of this change, which correctly noted that the loader gate
# below already makes this argument for legacy PATH lines and then failed to
# apply it to the record families the defect is actually about.
#
# The three sanctioned non-numeric siblings — TASK_BASE_REF_TRUSTED, _OWNER and
# _UNPROVEN — are not window records and are not emitted here; the readers never
# wanted them (each excluded them by hand) and the loader admits them by name.
cache_window_record_lines() {
  # (D287 r3) Captured FIRST, then filtered — not `{ ... || return 1; } | awk`,
  # which was the r2 shape. The defect there was the awk's trailing `|| true`,
  # which reset the pipeline's status to 0, so the caller's `|| return 1` could
  # never fire: both rebuild-skip guards were unreachable and the erasure
  # regression they were added to close stayed fully live, while the suite
  # reported green because every assertion checked output and none checked a
  # status. Found by review round 2.
  #
  # An earlier version of this comment called that shape "inert twice over",
  # adding that a `return` on the left of a pipe exits a subshell rather than
  # the function. The mechanism is real but it was NOT a second cause here:
  # this script runs under `set -uo pipefail` (line 14), so the subshell's 1
  # became the pipeline's status and `|| true` alone is what discarded it —
  # verified by repro, the same shape without `|| true` returns 1. Capturing
  # first is still the right form: it makes the status the caller reads a
  # property of the assignment rather than of pipefail staying enabled.
  local _starts
  _starts=$(cache_record_start_lines) || return 1
  printf '%s\n' "$_starts" | awk -v q="'" '
    function quoted(s, k,   v) {
      v = substr(s, length(k) + 2)
      if (length(v) < 2) return 0
      if (substr(v, 1, 1) != q) return 0
      if (substr(v, length(v), 1) != q) return 0
      if (index(substr(v, 2, length(v) - 2), q) != 0) return 0
      return 1
    }
    {
      if (index($0, "=") <= 1) next
      key = substr($0, 1, index($0, "=") - 1)
      if (key !~ /^TASK_(BASE_REF|HEAD_REF|OWNED|NARROWED|BASE_AT)_[0-9]+$/) next
      if (!quoted($0, key)) next
      print
    }
  ' 2>/dev/null
}

# (D287) Emit the cache's WHOLE records — start line plus every continuation
# line — for allowed keys only, dropping the rest. The loader's gate.
#
# WHY A GATE HERE AT ALL, superseding the D281 ruling that used to sit at the
# loader. That ruling declined a key filter on two grounds, and D287 falsifies
# the load-bearing one. It argued the only residual case was "a cache authored by
# something other than the two executors — at which point the attacker already
# has write access to a file bash sources." That is not the only case: an
# executor ITSELF could author a hostile record, because select_kept_window_records
# promoted a planted interior line and write_env_cache committed it. The upstream
# D275 allow-list also stops NEW poisoning without cleaning a cache already
# written by a pre-D275 hook — one that accepted PATH, BASH_ENV, LD_PRELOAD and
# the rest — and that line was sourced on every non-claim invocation until the next
# claim rebuilds the cache. Every machine that ran the old hook against a hostile
# response carries one until then.
#
# The ruling's OTHER ground was sound and is honoured rather than overturned: an
# allow-list must not cost the reassembly of a quoted multi-line value, which is
# the one thing this side does right and the ps1 had to work to imitate. So the
# records are reassembled here, quotes and all, and load_env_cache exports each
# value as data (D600): the shell never interprets the text. A record is admitted
# or dropped whole, so a multi-line TASK_TITLE still arrives as one value. One
# line per record is printed: KEY=, then the value with \\ for a backslash and \n
# for a line break.
#
# NO THIRD KEY LIST. Admission is STRIDE_HOOK_ENV_ALLOW — the same 17 documented
# hook-env names D275 fenced the server down to — plus the five client-owned
# `task_*_key` record families, plus the bare TASK_BASE_REF that the claim's own
# identity block writes. STRIDE_ is deliberately NOT admitted: nothing writes an
# executor tuning knob to the cache, so a STRIDE_ record could only be a forged
# or legacy one, and admitting it would re-open the D273 age-horizon knob.
#
# Fails closed on an unterminated quote for the same reason and by the same
# buffering as cache_record_start_lines: nothing is loaded, so the hook falls
# back to the server-supplied env applied immediately below it.
filter_cache_records() {
  local _allow
  [ -f "$ENV_CACHE" ] || return 0
  _allow=$(printf '%s' "$STRIDE_HOOK_ENV_ALLOW" | tr -d '[]"' | tr ',' ' ')
  LC_ALL=C awk -v q="'" -v allow="$_allow TASK_BASE_REF" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    # The value of one record as a single line, with each backslash written as
    # two and each line break as \n. A record is one complete quoted value, as
    # sq_escape writes it, with nothing before or after it; else bad is set.
    function decode(v,   i, c, out) {
      bad = 1; out = ""
      if (substr(v, 1, 1) != q) return ""
      for (i = 2; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == q) {
          if (i == length(v)) { bad = 0; return out }
          if (substr(v, i, 4) != q "\\" q q) return ""
          out = out q
          i += 3
        }
        else if (c == "\\") out = out "\\\\"
        else if (c == "\n") out = out "\\n"
        else out = out c
      }
      return ""
    }
    BEGIN {
      inq = 0; esc = 0; keep = 0; n = 0
      na = split(allow, a, " ")
      for (i = 1; i <= na; i++) if (a[i] != "") ok[a[i]] = 1
    }
    {
      # Outside a quoted value, every line decides its own fate: a record start
      # is admitted on its key, and anything else at this level is junk. Inside
      # one, the start line'"'"'s verdict carries, which is what keeps a
      # multi-line value whole.
      if (!inq) {
        keep = 0; plain = 0; rec = $0
        if (index($0, "=") > 1) {
          key = substr($0, 1, index($0, "=") - 1)
          # (D287 r2) Anchored, and charset-checked before anything else. The
          # family test used to be an unanchored prefix with no validation of
          # the key at all, so a start line such as
          # `TASK_OWNED_0;curl ...|sh; x=1` satisfied it. Not reachable
          # today, because extract_hook_env has
          # enforced this same charset on server keys since W1453 — but this
          # gate exists precisely to be the last line of defence for a cache the
          # file already treats as hostile, so it validates rather than assumes.
          if (key ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
            if (key in ok) keep = 1
            else if (key == "TASK_BASE_REF_TRUSTED" || key == "TASK_BASE_REF_OWNER" \
                     || key == "TASK_BASE_REF_UNPROVEN") keep = 1
            else if (key ~ /^TASK_(BASE_REF|HEAD_REF|OWNED|NARROWED|BASE_AT)_[0-9]+$/) { keep = 1; plain = 1 }
          }
        }
      }
      else rec = rec "\n" $0
      scan($0)
      if (keep && !inq) {
        val = decode(substr(rec, length(key) + 2))
        if (!bad && !(plain && index(val, q))) { n++; kept[n] = key "=" val }
      }
    }
    END { if (inq) exit 1; for (i = 1; i <= n; i++) print kept[i] }
  ' "$ENV_CACHE" 2>/dev/null || {
    # (D287 r3) The loader's degrade is the quietest one in the file and the
    # most confusing to hit: nothing is loaded, so the hook runs with no
    # TASK_ID, TASK_IDENTIFIER or TASK_TITLE and every downstream symptom looks
    # like a server problem. Say so here rather than leaving the operator to
    # infer it.
    #
    # Status is deliberately NOT propagated: the loader has nothing better to do
    # than continue with nothing. On the POST phase the server-supplied env is
    # applied immediately below, so the identity keys come back; on the PRE
    # phase (which is how after_doing is routed) they do NOT — apply_env_lines
    # is gated on `[ "$PHASE" = "post" ]` — so that invocation genuinely runs
    # without them. An earlier version of this comment cited the re-application
    # without that qualifier and was therefore only half true. Failing the hook
    # instead would be worse: a torn cache would then block completion rather
    # than degrade it.
    printf 'stride-hook: env cache could not be read (unterminated quote, or awk unavailable); continuing without cached values\n' >&2
    return 0
  }
}

# (D600) Exports the cached values as data: nothing in the cache is ever run as
# shell code. printf %b undoes only the two escapes filter_cache_records wrote.
load_env_cache() {
  local _rec _val
  while IFS= read -r _rec; do
    # For an empty text, printf -v in Bash 3.2 stores what it last printed.
    _val=${_rec#*=}
    [ -z "$_val" ] || printf -v _val '%b' "$_val"
    export "${_rec%%=*}=$_val"
  done < <(filter_cache_records)
}

# (D274) Liveness sweep for OPEN windows — the replacement for D268's
# open-window count cap, which could not tell a live enclosing outer from an
# abandoned claim and so evicted the outer. $1 = the sweep threshold, $2 =
# an optional reserved base-ref KEY to ignore. Prints a space-separated list
# of task ids whose OPEN window is provably dead, or nothing.
#
# Fail-safe by construction, because a false positive here is the very data
# loss this whole subsystem exists to prevent:
#   * below the threshold it runs no git at all and proves nothing dead, so
#     the ordinary cache (a handful of open windows) is untouched and pays
#     nothing;
#   * with an unreadable repository it returns empty, keeping every window;
#   * a record is called dead ONLY when its base does not resolve to a commit
#     at all. That is deliberately HALF of what another_open_window_exists
#     treats as unusable: that predicate also skips a base that is not an
#     ancestor of HEAD, and this sweep must NOT, because the two act on
#     different state. Ancestry is a property of where HEAD points right
#     NOW — a detached HEAD, a bisect, or a checkout of an older commit makes
#     a perfectly live outer's base a non-ancestor for as long as that lasts.
#     Skipping such a base is recoverable the moment HEAD comes back;
#     DELETING its record is not, and one claim during a bisect with more
#     than the threshold open would erase live anchors permanently — D274's
#     own outcome through a different door. Non-resolution is the only
#     irreversible signal, so it is the only one this sweep acts on.
#   * a base whose value is not even SHA-shaped is KEPT rather than swept:
#     unusable is not the same as provably dead, and keeping is the safe
#     direction.
# Openness is read from the cache FILE (base ids minus head ids) rather than
# from the sourced environment, matching the selector this feeds.
dead_open_window_ids() {
  local _sweep_at="${1:-0}" _reserve="${2:-}" _open _id _b _dead=""
  [ -f "$ENV_CACHE" ] || return 0
  _open=$( { cache_window_record_lines || true; } | awk -v reserve="$_reserve" '
    /^TASK_BASE_REF_[A-Za-z0-9_]*=/ {
      key = $0; sub(/=.*/, "", key)
      if (key == "TASK_BASE_REF_TRUSTED" || key == "TASK_BASE_REF_OWNER" \
          || key == "TASK_BASE_REF_UNPROVEN") next
      if (reserve != "" && key == reserve) next
      id = key; sub(/^TASK_BASE_REF_/, "", id)
      nb++; bid[nb] = id; bval[id] = substr($0, index($0, "=") + 1)
      next
    }
    /^TASK_HEAD_REF_[A-Za-z0-9_]*=/ {
      id = $0; sub(/^TASK_HEAD_REF_/, "", id); sub(/=.*/, "", id); head[id] = 1
    }
    END { for (i = 1; i <= nb; i++) if (!(bid[i] in head)) print bid[i] "\t" bval[bid[i]] }
  ' 2>/dev/null || true)
  [ -n "$_open" ] || return 0
  [ "$(printf '%s\n' "$_open" | wc -l | tr -d ' ')" -gt "$_sweep_at" ] || return 0
  (cd "$PROJECT_DIR" 2>/dev/null && git rev-parse --verify --quiet HEAD > /dev/null 2>&1) || return 0
  while IFS=$'\t' read -r _id _b; do
    [ -n "$_id" ] || continue
    _b="${_b#\'}"
    _b="${_b%\'}"
    # Only a SHA-shaped value can be PROVED absent; anything else is merely
    # unusable, which is not a licence to delete it.
    case "$_b" in
      "" | *[!0-9a-fA-F]*) continue ;;
    esac
    (cd "$PROJECT_DIR" 2>/dev/null \
      && git rev-parse --verify --quiet "${_b}^{commit}" > /dev/null 2>&1) \
      || _dead="${_dead} ${_id}"
  done <<< "$_open"
  printf '%s' "${_dead# }"
}

# (D268) Per-window eviction for the three per-task record families. The old
# per-family `tail -n 20` pipelines evicted the OLDEST record — structurally
# the longest-lived OUTER task's own anchor — so at 20 nested completions the
# outer task uploaded an empty snapshot for its real work.
#
# (D274) D268 pinned open windows but still capped them BY COUNT, and that cap
# reached the same defect from the other side. The cap kept the newest opens
# and dropped the oldest, and the oldest open window is structurally the live
# enclosing OUTER — while the twenty newer opens that triggered the eviction
# are exactly the ones kept. Measured on the hook itself: 19 concurrently open
# children left the outer's anchor and its deliverable intact; 20 lost both,
# and with two enclosing levels open, BOTH anchors went and both tasks
# completed with empty snapshots over real commits. No count cap can be made
# safe here. An open window is by definition a claim that has not completed,
# so any open window may still be live, and the order records happen to sit in
# the cache says nothing about which one is not; raising the cap only moves
# the boundary. The decided policy:
#   1. OPEN windows are NEVER evicted by a count cap. A window is open when
#      its TASK_BASE_REF_<id> has no TASK_HEAD_REF_<id> partner (the head is
#      written at completion), so a still-in-flight task's anchor never falls
#      to a cap however many newer claims arrive. Housekeeping must not cost
#      correctness, and evicting a live window costs a whole task's snapshot.
#   2. The count becomes a SWEEP THRESHOLD, not an eviction threshold. Above
#      STRIDE_OPEN_WINDOW_SWEEP_AT concurrently open windows, open windows are
#      tested for liveness and only the PROVABLY DEAD are dropped — a base
#      that does not resolve to a commit, and nothing else. Such a record is
#      one another_open_window_exists and the attribution walk already skip,
#      so dropping it removes nothing any reader would have used. When every
#      open window is live they are ALL kept: the selector deliberately
#      returns more than the threshold rather than erase live work.
#
#      STATED BOUND, and what it does NOT cover. The cache holds one
#      open-window record per claim whose base still resolves — so growth is
#      bounded by the number of claims whose base commit still exists, not by
#      history and not by a count. Be honest about the gap this leaves: on a
#      fast-forward-only trunk, which is what .stride.md's before_doing
#      produces (checkout main, pull --rebase, checkout -B), an ABANDONED
#      claim's base is a main commit that resolves forever, so the sweep will
#      never reap it. That population is bounded by nothing but the number of
#      claims that were abandoned, at one cache line each.
#      That is a deliberate trade, not an oversight. Bounding it by a count is
#      exactly what produced D274, because NOTHING IN THE CACHE distinguishes
#      an abandoned claim from a live enclosing outer — both are simply a base
#      with no head — so any count-based reaper must guess, and its wrong
#      guesses erase live work. Reaping abandoned claims properly needs a
#      signal the cache does not carry (claim age, or an unclaim that removes
#      the record), which is a separate change; until then this subsystem
#      prefers unbounded-but-tiny growth over erasing a live task's anchor.
#      Cost follows the same bound: above the threshold the sweep spends one
#      git process per open window, and a claim runs the selector twice (the
#      identity rewrite and finalize_before_doing), so it pays that twice.
#      Both are well inside the hook budget at any plausible open count.
#
#      The sweep is fail-safe in both directions — it runs no git at all below
#      the threshold, and when the repository cannot be read, or a base is not
#      even SHA-shaped, it proves nothing dead and keeps everything.
#   3. CLOSED windows newer than the oldest kept open window are ALL kept:
#      they are nested windows inside a live outer's window, and evicting one
#      would make the outer absorb that nested task's commits into its own
#      snapshot (a wrong-diff, strictly worse than the no-diff this subsystem
#      degrades to everywhere else). Cache growth from this clause is bounded
#      by the outer window's lifetime, at ~one line per nested completion.
#   4. CLOSED windows older than every open window cap at 20, oldest evicted
#      first — a window that predates every live claim cannot intersect any
#      live attribution.
#   5. Eviction is PER WINDOW, not per family — the decided answer to the
#      family-desync question: head/owned records are kept exactly when their
#      base survives, and an orphan head/owned record (no base partner) is
#      dropped, since attribution needs both ends and a half-bounded window
#      is unusable. The independent per-family caps could previously leave
#      one; this selector cannot.
# Emits the kept lines (base, then head, then owned, each family in cache
# order) from $ENV_CACHE. $1 (optional) is a base-ref KEY to exclude because
# the caller appends a fresh record for that task itself; the sweep threshold
# drops by one then, matching the pre-D274 cap's reserved-slot arithmetic.
select_kept_window_records() {
  local _reserve="${1:-}" _sweep_at="$STRIDE_OPEN_WINDOW_SWEEP_AT" _dead _recs
  [ -n "$_reserve" ] && _sweep_at=$((_sweep_at - 1))
  _dead=$(dead_open_window_ids "$_sweep_at" "$_reserve" || true)
  # (D287) THE PROMOTION SITE. These three greps used to run against the cache
  # FILE, so a record-shaped line planted inside a quoted value matched, was
  # kept, and was written back by write_env_cache as a record in its own right.
  # They now run against record-START lines only. Parsed ONCE and reused, not
  # three times: the fail-closed empty on a broken quote must be the same answer
  # for all three families, or a partly-parsed cache could keep a head record
  # whose base was dropped — precisely the orphan state the selector's kept[]
  # gate exists to prevent.
  # (D287 r2) NOT `|| true`. This function is the only one of the four whose
  # output is written BACK: by the time finalize_before_doing calls it, the
  # `_preserved` grep has already stripped every family line from the cache, so
  # an empty return here does not mean "read nothing this once" — it means the
  # rebuild commits a cache with every window record gone, permanently. When the
  # erased record is a live enclosing OUTER task's own anchor, that task's
  # completion finds no record, hits select_task_snapshot_base's owner-mismatch
  # refusal and uploads an EMPTY snapshot over real commits: the D274 outcome,
  # and the under-report direction this defect's own security note says must not
  # be traded for. So a parse failure propagates and both call sites skip the
  # rewrite, leaving the previous cache intact — write_env_cache's existing
  # contract. Found by the security review of this change; the first version
  # returned empty here and called it fail-closed.
  _recs=$(cache_window_record_lines) || return 1
  {
    printf '%s\n' "$_recs" | grep -e '^TASK_BASE_REF_[A-Za-z0-9_]*=' 2>/dev/null \
      | grep -v -e '^TASK_BASE_REF_TRUSTED=' -e '^TASK_BASE_REF_OWNER=' \
          -e '^TASK_BASE_REF_UNPROVEN=' || true
    printf '::FAMILY::\n'
    printf '%s\n' "$_recs" | grep -e '^TASK_HEAD_REF_[A-Za-z0-9_]*=' 2>/dev/null || true
    printf '::FAMILY::\n'
    printf '%s\n' "$_recs" | grep -e '^TASK_OWNED_[A-Za-z0-9_]*=' 2>/dev/null || true
  } | awk -v reserve="$_reserve" -v dead="$_dead" '
    BEGIN { if (dead != "") { nd = split(dead, _d, " "); for (k = 1; k <= nd; k++) deadid[_d[k]] = 1 } }
    $0 == "::FAMILY::" { fam++; next }
    fam == 0 {
      if (reserve != "" && index($0, reserve "=") == 1) next
      id = $0; sub(/^TASK_BASE_REF_/, "", id); sub(/=.*/, "", id)
      # (D274) A swept dead open window: its head/owned partners cannot
      # survive it, and the kept[] gate below drops them with it.
      if (id in deadid) next
      nb++; bline[nb] = $0; bid[nb] = id
      next
    }
    fam == 1 {
      id = $0; sub(/^TASK_HEAD_REF_/, "", id); sub(/=.*/, "", id)
      nh++; hline[nh] = $0; hid[nh] = id; head[id] = 1
      next
    }
    {
      id = $0; sub(/^TASK_OWNED_/, "", id); sub(/=.*/, "", id)
      no++; oline[no] = $0; oid[no] = id
    }
    END {
      for (i = 1; i <= nb; i++) open[i] = (bid[i] in head) ? 0 : 1
      # (D274) Every surviving open window is kept, however many there are.
      # The only open windows already gone are the ones the liveness sweep
      # proved dead before this awk ever saw them.
      for (i = 1; i <= nb; i++) if (open[i]) keep[i] = 1
      # anchor = oldest KEPT open window (keep[] holds only opens so far)
      anchor = 0
      for (i = 1; i <= nb; i++) if (keep[i]) { anchor = i; break }
      limit = (anchor > 0) ? anchor - 1 : nb
      c = 0
      for (i = limit; i >= 1; i--) if (!open[i]) { c++; if (c <= 20) keep[i] = 1 }
      if (anchor > 0) for (i = anchor; i <= nb; i++) if (!open[i]) keep[i] = 1
      for (i = 1; i <= nb; i++) if (keep[i]) { print bline[i]; kept[bid[i]] = 1 }
      for (i = 1; i <= nh; i++) if (hid[i] in kept) print hline[i]
      for (i = 1; i <= no; i++) if (oid[i] in kept) print oline[i]
    }'
}

# (D255) Compute the owned set for the loop delta H0..H1: space-separated full
# SHAs in rev-list order (newest first), capped at 20; over the cap prints the
# OVERFLOW sentinel; identical endpoints print nothing (the empty record).
compute_owned_set() {
  local _h0="${1:-}" _h1="${2:-}" _sha _out="" _count=0
  [ -n "$_h0" ] && [ -n "$_h1" ] || return 0
  [ "$_h0" = "$_h1" ] && return 0
  while IFS= read -r _sha; do
    [ -n "$_sha" ] || continue
    _count=$((_count + 1))
    if [ "$_count" -gt 20 ]; then
      printf '%s' "$STRIDE_OWNED_OVERFLOW"
      return 0
    fi
    if [ -n "$_out" ]; then _out="${_out} ${_sha}"; else _out="$_sha"; fi
  done <<< "$( (cd "$PROJECT_DIR" 2>/dev/null && git rev-list "${_h0}..${_h1}" 2>/dev/null) || true)"
  printf '%s' "$_out"
}

# (D255) Convert a non-empty owned set into one "<from> <to>" range line for
# expand_own_ranges. The set is contiguous by construction (a single H0..H1
# delta), so the range is <oldest>^ <newest>. Prints nothing — callers fall
# back — when the set is empty/OVERFLOW or the oldest commit's parent does not
# resolve (root commit, or a rebase already rewrote the SHAs away; matching
# nothing over-reports, the documented safer failure).
owned_set_to_range() {
  local _set="${1:-}" _s _first="" _last=""
  [ -n "$_set" ] || return 0
  [ "$_set" = "$STRIDE_OWNED_OVERFLOW" ] && return 0
  for _s in $_set; do
    [ -n "$_first" ] || _first="$_s"
    _last="$_s"
  done
  [ -n "$_last" ] || return 0
  (cd "$PROJECT_DIR" 2>/dev/null && git rev-parse --verify "${_last}^" > /dev/null 2>&1) || return 0
  printf '%s^ %s' "$_last" "$_first"
}

# (D273) The claim-time stamp for a per-task window, and the horizon that
# decides when one is too old to keep vouching in another_open_window_exists.
#
# Nothing else ages an open window out. There is no unclaim path in this
# script, claim expiry is server-side only, and D274 made the position
# stronger, not weaker: it removed D268's open-window COUNT cap outright
# because no count can distinguish a live enclosing outer from an abandoned
# claim, so open windows are now pinned unconditionally and the only aging
# left — dead_open_window_ids — retires a record solely when its base fails
# to resolve. D274's own comment states the residue: on a fast-forward-only
# trunk an abandoned claim's base is a main commit that resolves forever, so
# that sweep can never reap it. One such record re-enabled the D255 narrowing
# for every later outermost task in the checkout, permanently — the D271
# under-report, resurrected by a record with no owner. This is that bound.
task_base_at_key() { task_record_key 'TASK_BASE_AT_' "${1:-}"; }

# Epoch seconds recorded when the given task's window opened, or empty.
task_base_at_for() {
  local _key
  _key=$(task_base_at_key "${1:-}")
  [ -n "$_key" ] || return 1
  read_task_record "$_key"
}

#
# 4 hours matches the orchestrator activation marker's own freshness window
# (skills/stride-workflow/SKILL.md: markers older than started_at + 4h are
# treated as stale). Past it the session that opened the window is presumed
# dead, and this plugin already says so about its own marker.
#
# The trade is deliberate and one-sided: an outer window that legitimately
# outlives the horizon stops absorbing, so tasks nesting inside it take the
# wide path and OVER-report — the same safe direction D271 chose, and never
# the under-report this exists to prevent.
#
# STRIDE_OPEN_WINDOW_MAX_AGE_SECS overrides the default. It is validated
# digits-only and used solely as an arithmetic operand, never interpolated
# into a command string; any other value falls back to the default rather
# than disabling the check.
open_window_max_age_secs() {
  local _v="${STRIDE_OPEN_WINDOW_MAX_AGE_SECS:-}"
  case "$_v" in
    '' | *[!0-9]*) printf '14400'; return 0 ;;
  esac
  # Width matters as much as shape. `test -gt` parses with strtoimax, so a
  # value past 2^63 makes the comparison an ERROR rather than a false — and
  # with no `set -e` the `&& continue` just short-circuits, so the age check
  # stops running and narrowing silently comes back. That is the one direction
  # this function must never fail in, so an out-of-range value degrades to the
  # documented default exactly as a non-numeric one does. Ten digits is ~317
  # years, well past any horizon anyone means.
  [ "${#_v}" -le 10 ] || { printf '14400'; return 0; }
  printf '%s' "$_v"
}

# (D271) TRUE (status 0) when some task OTHER than $1 has an OPEN window on
# record — a TASK_BASE_REF_<id> line with no TASK_HEAD_REF_<id> partner (the
# head is written only at completion; the same open-window definition D268's
# select_kept_window_records uses). Decides whether the D255 owned-set
# narrowing is safe for the completing task's own capture: the commits the
# narrowing drops (base..H0 — manual mid-task commits) can only be absorbed
# by a window that is still open, so with no other open window the completing
# task is OUTERMOST and must keep the wide D244 purity/window path instead.
# Closed windows deliberately do not count: a sibling that already completed
# can never absorb anything. Bases are read from the cache FILE and heads via
# the sourced env, matching attributed_commit_ranges, so this predicate stays
# consistent with the attribution walk it gates — including its validation:
# a candidate base must resolve AND be an ancestor of HEAD, or the line is a
# stale record (a garbage or rebase-orphaned SHA), not a live window. Without
# that check a single dead base-without-head cache line would flip this
# predicate forever — no unclaim path ever removes one, and D268 eviction
# deliberately pins open windows — narrowing every later outermost task in
# the checkout and silently resurrecting the exact D271 under-report. The
# skip direction is the safe one: treating a dubious line as no-window means
# the wide path, which over-reports but never loses this task's own work.
# (D273) The lifecycle gap that note recorded is now closed by the age check
# below: a genuinely abandoned claim leaves a resolvable, ancestor
# base-without-head line that no unclaim path ever removes, so without an age
# horizon one dead record vouches as a live absorber forever.
another_open_window_exists() {
  local _self="${1:-}" _self_key="" _line _bkey _id _b _bt _age _now _max_age
  [ -n "$_self" ] && _self_key=$(task_base_ref_key "$_self")
  # (D273) Resolve the clock and the horizon once, outside the loop. Without a
  # usable clock the age check cannot run, and the D271 rule is that every
  # validation failure takes the wide path — so answer "no open window" rather
  # than vouching for records this predicate cannot age.
  _now=$(date +%s 2>/dev/null || printf '')
  case "$_now" in
    '' | *[!0-9]*) return 1 ;;
  esac
  _max_age=$(open_window_max_age_secs)
  while IFS= read -r _line; do
    [ -n "$_line" ] || continue
    _bkey="${_line%%=*}"
    [ -n "$_self_key" ] && [ "$_bkey" = "$_self_key" ] && continue
    case "$_bkey" in
      TASK_BASE_REF_TRUSTED | TASK_BASE_REF_OWNER | TASK_BASE_REF_UNPROVEN) continue ;;
    esac
    _id="${_bkey#TASK_BASE_REF_}"
    [ -n "$(task_head_ref_for "$_id")" ] && continue
    _b="${_line#*=}"
    _b="${_b#\'}"
    _b="${_b%\'}"
    [ -n "$_b" ] || continue
    (cd "$PROJECT_DIR" 2>/dev/null \
      && git rev-parse --verify --quiet "${_b}^{commit}" > /dev/null 2>&1 \
      && git merge-base --is-ancestor "$_b" HEAD 2>/dev/null) || continue
    # (D273) Resolvable and an ancestor is necessary but not sufficient: an
    # abandoned claim leaves exactly that shape behind permanently. Age the
    # record out by WHEN THE WINDOW WAS OPENED, read from the TASK_BASE_AT_<id>
    # stamp its own claim wrote.
    #
    # The stamp exists because the obvious free signal is wrong. The base
    # commit's committer time (`git show -s --format=%ct`) measures when the
    # repo last moved, not when the claim happened: a task claiming on a HEAD
    # that is already older than the horizon — the ordinary case at the start
    # of a session, and for the whole life of a long outer window that never
    # re-anchors — would read as abandoned from its first nested completion
    # onward. That silently disables the D255 narrowing 23u/23w pin, in the
    # common case rather than a corner, and no fixture that commits just
    # before claiming can see it. The direction is safe, but a "safe" answer
    # given almost always is not the behaviour this predicate is for.
    #
    # A MISSING stamp reads as dead, and that is deliberate rather than
    # conservative-by-accident: every window opened by a hook carrying this
    # change is stamped at claim, so an unstamped record was written by an
    # older version — which makes it, by construction, from an earlier
    # session. That is exactly the abandoned population this closes, and it
    # needs no migration. A mixed-version checkout costs the older agent's
    # live window the narrowing, which over-reports; the one direction D271
    # forbids stays unreachable. Age exactly AT the horizon counts as live
    # (strict -gt).
    _bt=$(task_base_at_for "$_id") || _bt=""
    # Digits-only is NOT enough on either count, and both failures were
    # reproduced. A leading zero makes `$(( ))` read the stamp as OCTAL, and
    # `08` is not a valid octal literal — under bash 3.2 (the macOS default
    # this hook runs on) that is a FATAL expansion error, so it does not skip
    # the record, it kills the hook mid-completion. A value past 2^63 wraps
    # silently instead, making the difference hugely negative and the dead
    # record read LIVE — the under-report direction, and the same trap the
    # horizon override already guards on its side. Bound the width and force
    # base 10; `date +%s` produces neither shape, so anything that trips this
    # was written by something other than a claim.
    case "$_bt" in
      '' | *[!0-9]*) continue ;;
    esac
    [ "${#_bt}" -le 10 ] || continue
    # The age needs a LOWER bound as well as an upper one. A stamp ahead of the
    # clock is not a small age, it is a NEGATIVE one, and negative trivially
    # passes `-gt $_max_age` — so a window stamped in the future would vouch as
    # live for as long as the stamp stayed ahead, which is exactly the
    # forever-live record this whole check exists to retire. Reachable without
    # tampering: a clock corrected backwards after NTP or a suspend, or a
    # checkout shared between hosts that disagree on time. A stamp that cannot
    # be a valid age is a validation failure like any other, so it takes the
    # wide path.
    _age=$((_now - 10#$_bt))
    [ "$_age" -ge 0 ] || continue
    [ "$_age" -gt "$_max_age" ] && continue
    return 0
  done <<< "$( { cache_window_record_lines || true; } | grep -e '^TASK_BASE_REF_[A-Za-z0-9_]*=' 2>/dev/null || true)"
  return 1
}

# (D273) Answer the D255 outermost gate for a RETRY. $1 is the narrowed= value
# the primary capture persisted for THIS task (empty when the state file
# predates D273, belongs to another task, or was never written); $2 is the
# task id. TRUE (status 0) means narrow.
#
# A verdict reached at capture time is a FACT ABOUT THAT CAPTURE. Re-deriving
# it at retry time asks a different question — "is a window open NOW" — and a
# completion landing in the gap between a failed PUT and before_review changes
# the answer, so the retry uploaded a wide snapshot over a narrowed one and
# double-attributed a commit. Replaying removes the gap entirely.
#
# The value is compared, never executed or interpolated. Only the exact literal
# `yes` narrows: `no` and ANY other content — a truncated write, a hand-edited
# line, a tampered file — fall through to the wide path, which over-reports but
# can never lose this task's own work. Only a genuinely ABSENT verdict
# re-derives, which is exactly the older-state-file case that must keep
# behaving as it did before this change.
replay_narrowing_decision() {
  case "${1:-}" in
    yes) return 0 ;;
    '') another_open_window_exists "${2:-}" ;;
    *) return 1 ;;
  esac
}

# (D273) The per-task home for that verdict, mirroring the TASK_OWNED_ family.
# .stride-diff-upload-state carries a `narrowed=` line too, but it holds ONE
# task at a time and record_diff_upload_state TRUNCATES it — so the interleaved
# completion this fix is about (another task completing between a failed PUT
# and before_review) overwrites the state file with its own task_id and the
# verdict is gone exactly when it is needed. A per-task record survives that,
# because a completion only rewrites the line it owns.
#
# LIFETIME IS BOUNDED WITHOUT ANY EVICTION CHANGE. Reads happen between a
# capture and that same completion's before_review — seconds to minutes — and
# the next claim rebuilds the cache from select_kept_window_records, which
# emits only the base/head/owned families and therefore drops this one
# wholesale. A record that outlives its completion is cleared by the next
# claim, and until then it is one short line. Nothing here touches D268/D274
# eviction policy.
task_narrowed_key() { task_record_key 'TASK_NARROWED_' "${1:-}"; }

task_narrowed_for() {
  local _key
  _key=$(task_narrowed_key "${1:-}")
  [ -n "$_key" ] || return 1
  read_task_record "$_key"
}

# Best-effort, never fatal — a missing record only means the resolver falls
# back to the state file and then to re-derivation.
record_task_narrowed() {
  local _tid="${1:-}" _val="${2:-}" _key
  [ -n "$_tid" ] || return 0
  _key=$(task_narrowed_key "$_tid")
  [ -n "$_key" ] || return 0
  # (D288 r3) Filter status consumed here, not left to the sink — see
  # record_task_head_ref.
  local _body
  # The bail is diagnosed, not silent. Bailing here skips write_env_cache
  # entirely, so the sink gates' messages are unreachable from this site and a
  # refusal would otherwise produce no stderr at all - which is the failure
  # mode this whole defect is about, in miniature.
  _body=$(drop_cache_key "$_key") || {
    printf 'stride-hook: could not filter the env cache for %s; keeping the previous cache (%s)\n' \
      "$_key" "$ENV_CACHE" >&2
    return 0
  }
  {
    [ -n "$_body" ] && printf '%s\n' "$_body"
    printf "%s=%s\n" "$_key" "$(sq_escape "$_val")"
  } | write_env_cache --preserve-from-cache || true
  return 0
}

# (D273) The capture-time verdict for $1, from the per-task record first and
# the state file's `narrowed=` line second. Empty means no verdict is on
# record and the caller must re-derive — the older-state-file case, and the
# case where a claim rebuilt the cache between capture and retry.
resolve_capture_narrowing() {
  local _rec
  _rec=$(task_narrowed_for "${1:-}") || _rec=""
  if [ -n "$_rec" ]; then
    printf '%s' "$_rec"
    return 0
  fi
  printf '%s' "${2:-}"
}

# (D236) capture_changed_files diffs base..working-tree, so every commit made
# between an outer task's claim and its completion lands in that task's
# snapshot — including commits from tasks that claimed, worked and completed
# inside the outer task's window. Measured on W2066's sequence: claim A,
# claim+complete B and C from inside A, complete A, and A's snapshot was
# [fileB.txt, fileC.txt, outerA.txt] when only outerA.txt is A's. Dispatcher
# mode makes that routine rather than exotic.
#
# (D244) The under-reporting direction of the window model is closed by the
# per-window PURITY classification below. The original limitation: a commit the
# OUTER task makes WHILE a nested task is in flight falls inside that nested
# task's (base, head] window, so the flat window union attributed it to the
# child and the outer task's snapshot lost it. Measured: claim A, claim B,
# A commits, B commits, complete B, complete A gave B=[nested_b, outer_during]
# and A=[outer_after] — A lost outer_during.
#
# True per-COMMIT ownership is NOT recoverable from topology: hooks fire only
# on claim/complete, so nothing observes the interior of a window, and two
# commits that both exist before the next hook invocation are topologically
# indistinguishable (D244's investigation verified this twice). What topology
# DOES decide per window: how many of its commits no OTHER recorded window
# covers (its RESIDUAL). One residual commit is the window task's own
# auto-commit — the window is PURE and its whole span is subtracted, exactly
# the D236 behaviour. Two or more residual commits mean at least one was
# authored outside any nested task (the outer task committing mid-window) and
# topology cannot say which — the window is AMBIGUOUS, only the commits other
# windows cover are subtracted, and the residual falls through into the
# caller's own snapshot (over-report, the documented safer failure).
#
# (D255) On top of that fallback sits an ADDITIVE per-window ownership signal:
# run_stride_section records the HEAD delta around the after_doing command
# loop as TASK_OWNED_<id> (see task_owned_key and friends). A NON-EMPTY,
# non-OVERFLOW record names that window's commits exactly — the purity
# classification is superseded for that window, the completing task's own
# capture narrows to exactly its delta, and a later outer completion subtracts
# exactly those SHAs. Absent, EMPTY, or OVERFLOW records keep the purity
# fallback above: OVERFLOW because a truncated list would mis-subtract, and
# EMPTY because with manual (non-hook-mediated) commits "the loop authored
# nothing" does not mean "the task authored nothing" — a zero-commit hook run
# beside a manual commit is exactly the ambiguity topology cannot resolve, so
# the zero-commit-steal geometry (D244's P2 probe) deliberately remains the
# open, documented behaviour (test 23v pins it). STRIDE_NO_OWN_COMMITS
# sentinel semantics are unchanged. Test 23r pins the fallback keeping the
# outer's mid-window commit; 23u/23w/23x pin hook-mediated ownership.
#
# (D272) That steal RATCHETS, and the amplification is pinned rather than
# fixed — a decision, not an oversight. Each childless window subtracted here
# joins the covered set, which re-grounds the NEXT childless window's residual
# to 1, so k childless completions interleaved with k outer commits strip all k
# from their author's snapshot; at k = the outer's commit count the walk below
# yields no runs and emits STRIDE_NO_OWN_COMMITS — an EMPTY snapshot for a task
# that really committed, colliding with the sentinel's legitimate meaning.
# 23v2 pins k=2, the k=3 terminal shape, the two shapes that do NOT ratchet
# (an empty window has nothing to steal; a real-commit child's owned record
# supersedes its window and breaks the chain), and that the victim is whichever
# ENCLOSING task committed inside the window at ANY depth — a childless
# grandchild takes the middle task's commit and leaves the outermost intact.
# Do not read the empty snapshot as this shape's signature: it appears only
# when the victim's tree is clean at completion. With ANY uncommitted work the
# same terminal loss uploads an ordinary-looking non-empty snapshot (just the
# WIP), so there is no artifact-level tell at all — measured, and the reason
# the pin exists rather than a detection rule.
#
# The obvious fix — a PRESENT-and-empty record on a NONEMPTY window becomes
# subtract-nothing — was implemented behind a flag and MEASURED against the
# suite before being declined: 665 → 652 passed, 13 failed. Nine of the 13 are
# pre-existing pins — 23j, 23n ×3 (its outer's paths, its hunk of a file both
# touched, and its no-commits-of-its-own case), 23o, 23p ×2, 23q, 23v — and the
# other four are 23v2's own ratchet assertions flipping, which is the branch
# working. It is not scoped to this geometry because it is
# not scoped to this SIGNAL: every fixture whose after_doing does not commit
# records a present-and-empty set on EVERY window, so the branch stops
# subtracting nested windows at all for hand-committing agents — 23j's outer
# came back [fileB.txt, outerA.txt] and 23p's outermost [deepC.txt, midB.txt,
# topA.txt]. That is not "W2066 re-opened for 23n's geometry"; it is D236
# reverted for the whole fallback world. 23n and 23v are the same shape to
# every signal attribution has (one-commit window, present-and-empty record),
# differing only in who authored the commit — which is exactly what topology
# cannot see — so no branch keyed on that record can keep one and fix the
# other. Narrowing instead which windows may GROUND another window's purity
# (excluding weak-pure ones from the fixpoint pool) does break the chain, but
# on the same measurement it degrades every nested fallback geometry toward
# over-report as well, and each of those is its own decided trade (23p, 23s);
# it is recorded here as the live candidate if the ratchet is ever re-decided.
#
# Two things the cap does NOT do for this, both measured rather than reasoned,
# because the obvious reading of D268 is that it eventually bounds the cascade
# and it does not. (1) The 20-window cap is UNREACHABLE while the victim is
# open: select_kept_window_records keeps every CLOSED window newer than the
# oldest kept OPEN one, so 22 childless windows inside one live outer evicted
# nothing (23 base records live) and all 22 of its commits were stolen. k is
# bounded by the session, not by the cache. (2) Nested-window eviction would
# only ever RESTORE a stolen commit to its author — removing a window removes
# coverage — but that is vacuous here for the same reason, and it is NOT the
# eviction this fleet actually hits. The one that fires is the OPEN-window cap,
# which evicts the OLDEST open window — structurally the live outer, not the
# abandoned claims this comment's neighbours reason about — and its direction
# is total loss, not restoration. Filed separately; it is D268's own selector,
# reachable with no ratchet involved at all.
#
# (D236) The commit RANGES that belong to the completing task, one per line as
# "<from> <to>" (a git range from..to). Empty output means "no nested work to
# subtract" and the caller keeps its ordinary single-base path unchanged.
#
# Why ranges rather than one anchor: a nested task completes before the outer
# one, so its commits are contiguous — but the OUTER task may have committed
# both before and after that window. Its own commits are therefore one or more
# contiguous RUNS separated by nested windows, and each run is expressible as a
# git range. The common shape (dispatch, then the outer task's own auto-commit
# at completion) is a single run; the interleaved shape W2066 actually produced
# is two. A single anchor cannot express two runs, which is why this returns a
# list.
attributed_commit_ranges() {
  local _own_base="${1:-}" _self="${2:-}"
  [ -n "$_own_base" ] || return 0
  command -v git > /dev/null 2>&1 || return 0
  git rev-parse --verify "$_own_base" > /dev/null 2>&1 || return 0

  local _self_key=""
  [ -n "$_self" ] && _self_key=$(task_base_ref_key "$_self")

  # Collect every OTHER task's window. A window needs BOTH ends: the base says
  # where it started, the D236 head record says where it stopped. Without the
  # end marker the window cannot be bounded, so it is skipped rather than
  # guessed at — that degrades to today's behaviour, never to a wrong diff.
  local _windows="" _line _bkey _id _b _h
  local _owned_rec _oc _superseded="" _owned_covered=""
  while IFS= read -r _line; do
    [ -n "$_line" ] || continue
    _bkey="${_line%%=*}"
    [ "$_bkey" = "$_self_key" ] && continue
    case "$_bkey" in
      TASK_BASE_REF_TRUSTED | TASK_BASE_REF_OWNER | TASK_BASE_REF_UNPROVEN) continue ;;
    esac
    _id="${_bkey#TASK_BASE_REF_}"
    _b="${_line#*=}"; _b="${_b#\'}"; _b="${_b%\'}"
    _h=$(task_head_ref_for "$_id")
    [ -n "$_b" ] && [ -n "$_h" ] || continue
    git rev-parse --verify "$_b" > /dev/null 2>&1 || continue
    git rev-parse --verify "$_h" > /dev/null 2>&1 || continue
    git merge-base --is-ancestor "$_own_base" "$_b" 2>/dev/null || continue
    git merge-base --is-ancestor "$_h" HEAD 2>/dev/null || continue
    # (D255) A window whose task recorded a NON-EMPTY owned set names its
    # commits exactly — the purity heuristic is superseded for that window.
    # Empty, OVERFLOW, and absent all fall back to the D244 classification:
    # OVERFLOW because a truncated list would mis-subtract, and empty because
    # with manual (non-hook-mediated) commits "the loop authored nothing" does
    # not mean "the task authored nothing" — treating '' as subtract-nothing
    # re-opens W2066 for every task whose agent commits by hand (23n's exact
    # fixture geometry). SHAs a later rebase orphaned simply match nothing in
    # the walk below → over-report, the documented safer failure.
    _owned_rec=""
    if _owned_rec=$(task_owned_for "$_id") \
      && [ -n "$_owned_rec" ] && [ "$_owned_rec" != "$STRIDE_OWNED_OVERFLOW" ]; then
      _superseded="${_superseded}${_b} ${_h}"$'\n'
      for _oc in $_owned_rec; do
        _owned_covered="${_owned_covered}${_oc}"$'\n'
      done
    fi
    _windows="${_windows}${_b} ${_h}"$'\n'
  done <<< "$( { cache_window_record_lines || true; } | grep -e '^TASK_BASE_REF_[A-Za-z0-9_]*=' 2>/dev/null || true)"

  [ -n "$_windows" ] || return 0

  # (D244/D256) Classify each window before subtracting it, instead of pouring
  # every window into one flat union. Per window: expand it once with rev-list
  # (`<base>..<head>` is base-EXCLUSIVE, which is load-bearing — a nested
  # task's base is normally the outer task's own last commit, and including it
  # attributed the outer's work to its child), then count its RESIDUAL — the
  # commits nothing KNOWN covers. Residual <= 1: the window is PURE (the one
  # residual commit is that task's own auto-commit) and its full span joins the
  # covered set, exactly the D236 behaviour. Residual >= 2: the window is
  # AMBIGUOUS — an outer commit landed mid-window and cannot be told apart from
  # the task's own — so it contributes NOTHING and its commits fall through to
  # the caller (over-reporting, the safer failure).
  #
  # (D256) What counts as "known" is a PURITY FIXPOINT, not the union of all
  # other windows. D244 computed each residual against every other window's
  # full span, and that let two windows open CONCURRENTLY (both bases predating
  # the outer's mid-window commit) mutually "cover" the commits they merely
  # share: each residual dropped to <= 1, both misclassified PURE, and the
  # union subtracted the outer's own commit — losing work from its author's
  # snapshot, the exact direction D244 exists to close. Mutual coverage is
  # evidence of AMBIGUITY, not purity: a commit has one owner. So windows are
  # classified smallest-set-first, and a window's residual is reduced only by
  # (a) commits in a D255 owned record — exact per-commit ownership, no
  # nesting needed — and (b) the sets of windows ALREADY classified PURE that
  # NEST inside this window (subset, never mere intersection, never an
  # ambiguous window). In the sibling geometry neither sibling finds a pure
  # sub-window, both read AMBIGUOUS, and the outer keeps its commit while
  # absorbing the siblings' — over-reporting, the documented safer failure.
  # Cost: proper nesting with clean windows (23p) classifies identically; the
  # 23s depth-3 geometry, which is topologically IDENTICAL to the sibling
  # repro (per-commit ownership is not recoverable from topology — see the
  # header comment), now resolves the same way the sibling case must: the
  # outer over-reports instead of a window whose residual was explained by an
  # ambiguous neighbour subtracting. That loss-vs-noise trade is decided in
  # favour of never losing an author's commit; 23s pins it. Sets live in a
  # scratch dir (newline SHA files; wc/grep do the set algebra) — if mktemp
  # fails, every fallback window is treated as AMBIGUOUS, which degrades to
  # pure over-report, never to a lost commit. The rev-list expansion stays
  # O(n) and the subset tests O(n^2) in recorded windows, bounded by the
  # cache cap — well inside the hook budget the flat union was sized for.
  local _w _wb _wh _covered_set="" _set_i
  local _fixdir _fx_n=0 _fx_order="" _fx_pool="" _fx_f _fx_p _fx_size _fx_idx _residual_count
  _fixdir=$(mktemp -d 2>/dev/null) || _fixdir=""
  if [ -n "$_fixdir" ]; then
    printf '%s' "$_owned_covered" > "$_fixdir/owned"
    while IFS= read -r _w; do
      [ -n "$_w" ] || continue
      # (D255) Owned windows contribute their exact SHAs (already collected in
      # _owned_covered, which also seeds the fixpoint's known set) and skip
      # classification.
      if [ -n "$_superseded" ] && printf '%s' "$_superseded" | grep -qxF -- "$_w"; then
        continue
      fi
      _wb="${_w%% *}"; _wh="${_w##* }"
      _set_i=$(git rev-list "${_wb}..${_wh}" 2>/dev/null || true)
      [ -n "$_set_i" ] || continue
      _fx_n=$((_fx_n + 1))
      printf '%s\n' "$_set_i" > "$_fixdir/set_$_fx_n"
      _fx_size=$(wc -l < "$_fixdir/set_$_fx_n" | tr -d ' ')
      _fx_order="${_fx_order}${_fx_size} ${_fx_n}"$'\n'
    done <<< "$_windows"
    # Duplicate base+head lines collapse to identical set files; the first
    # classifies on its own merits and the duplicate then nests inside it —
    # same disposition as the old identical-line skip, stated so the removal
    # of that skip is deliberate rather than lost.
    while IFS= read -r _fx_idx; do
      [ -n "$_fx_idx" ] || continue
      _fx_idx="${_fx_idx#* }"
      _fx_f="$_fixdir/set_$_fx_idx"
      : > "$_fixdir/cov"
      [ -s "$_fixdir/owned" ] && grep -xFf "$_fixdir/owned" "$_fx_f" >> "$_fixdir/cov" 2>/dev/null
      for _fx_p in $_fx_pool; do
        # Pool set ⊆ this set? (non-empty, and no line of it falls outside)
        if [ -s "$_fx_p" ] && ! grep -vxFf "$_fx_f" "$_fx_p" 2>/dev/null | grep -q .; then
          cat "$_fx_p" >> "$_fixdir/cov"
        fi
      done
      if [ -s "$_fixdir/cov" ]; then
        _residual_count=$(grep -cvxFf "$_fixdir/cov" "$_fx_f" 2>/dev/null || true)
      else
        _residual_count=$(wc -l < "$_fx_f" | tr -d ' ')
      fi
      # An errored count (empty) defaults to the full set size, never to 0 —
      # every failure in this fixpoint must degrade toward AMBIGUOUS
      # (over-report), and a zero default is the one branch that would fail
      # toward subtracting a span, i.e. toward lost work.
      [ -n "$_residual_count" ] || _residual_count=$(wc -l < "$_fx_f" | tr -d ' ')
      if [ "${_residual_count:-1}" -le 1 ]; then
        _covered_set="${_covered_set}$(cat "$_fx_f")"$'\n'
        _fx_pool="$_fx_pool $_fx_f"
      fi
    done <<< "$(printf '%s' "$_fx_order" | sort -n -k1,1 -k2,2)"
    rm -rf "$_fixdir"
  fi

  # (D255) Owned windows' exact SHAs join the covered set alongside the
  # classified windows' contributions.
  _covered_set="${_covered_set}${_owned_covered}"

  # Walk the task's range oldest-first, dropping covered commits and grouping
  # the survivors into contiguous runs.
  local _run_start="" _run_prev="" _out=""
  while IFS= read -r _c; do
    [ -n "$_c" ] || continue
    if printf '%s' "$_covered_set" | grep -qxF "$_c"; then
      # A nested commit closes any run that was open.
      if [ -n "$_run_start" ]; then
        _out="${_out}${_run_start}^ ${_run_prev}"$'\n'
        _run_start=""; _run_prev=""
      fi
      continue
    fi
    [ -z "$_run_start" ] && _run_start="$_c"
    _run_prev="$_c"
  done <<< "$(git rev-list --reverse "${_own_base}..HEAD" 2>/dev/null || true)"
  [ -n "$_run_start" ] && _out="${_out}${_run_start}^ ${_run_prev}"$'\n'

  # EMPTY OUTPUT IS AMBIGUOUS, so it is never used to mean two things. No
  # output at all means "no nested window applies here" and the caller keeps
  # its ordinary single-base behaviour. But a task whose commits were ALL made
  # by nested tasks — the outer task whose own deliverable lives in a gitignored
  # subrepo, so it has no outer-repo commits of its own — also produces zero
  # runs, and that must yield an EMPTY snapshot rather than falling back to the
  # base and absorbing its children's work. The sentinel keeps the two apart.
  if [ -z "$_out" ]; then
    printf '%s' "$STRIDE_NO_OWN_COMMITS"
    return 0
  fi
  printf '%s' "$_out"
  return 0
}
# (D226) Choose the diff anchor for the task actually being completed, in
# precedence order:
#   1. the per-task record written by THAT task's own claim — survives any
#      number of nested claims, so the outer task keeps its own base;
#   2. the shared TASK_BASE_REF, when nothing proves it belongs elsewhere —
#      caches written before this fix carry no owner stamp, and refusing them
#      would break diff capture for every task already in flight on upgrade;
#   3. REFUSE, when the shared base carries an owner stamp naming a DIFFERENT
#      task. A wrong diff presented as correct is worse than no diff, and the
#      pipeline already treats `[]` as a valid shape (test 8d).
# Prints the base on stdout; returns 1 for the refusal case. The refusal is
# announced on stderr because silence is the actual defect being fixed here.
select_task_snapshot_base() {
  local _tid="${1:-}" _own _owner
  _own=$(task_base_ref_for "$_tid")
  if [ -n "$_own" ]; then
    printf '%s' "$_own"
    return 0
  fi
  _owner="${TASK_BASE_REF_OWNER:-}"
  if [ -n "$_tid" ] && [ -n "$_owner" ] && [ "$_owner" != "$_tid" ]; then
    printf 'stride-hook: REFUSING the changed_files diff for task %s — cached TASK_BASE_REF %s was written by task %s, so the captured diff would belong to another task. Uploading an empty snapshot instead.\n' \
      "$_tid" "${TASK_BASE_REF:-<empty>}" "$_owner" >&2
    return 1
  fi
  # A base whose claim could not prove WHOSE it was. Without this the absence
  # of a stamp reads identically to a legacy cache, and rule 2 hands out the
  # base anyway — so two claims that both declined the gate (one systematic
  # cause, an oversized response, happening twice in a window) leave an outer
  # task diffing from a nested claim's base with nothing to contradict. The
  # marker is what separates "written by this version, owner unknown" from
  # "written before this version existed": a legacy cache has neither marker
  # nor record, so it still captures and pitfall 1 stands.
  if [ -n "$_tid" ] && [ "${TASK_BASE_REF_UNPROVEN:-}" = "1" ]; then
    printf 'stride-hook: REFUSING the changed_files diff for task %s — cached TASK_BASE_REF %s was written by a claim that could not prove which task it belonged to, and no base is recorded for this task. Uploading an empty snapshot instead.\n' \
      "$_tid" "${TASK_BASE_REF:-<empty>}" >&2
    return 1
  fi
  printf '%s' "${TASK_BASE_REF:-}"
  return 0
}

# Helper: persist the per-file diff snapshot, then fire-and-forget PUT it to
# the Stride server. Runs only for after_doing; capture and upload failures
# are both non-fatal. The URL and token come from .stride_auth.md only
# (stride_heartbeat_auth_url / stride_heartbeat_auth_token), never from the
# agent's command (D599); without both, nothing is sent.
# Placed before the early-return guards so tests can source this script and
# invoke finalize_after_doing in isolation.
finalize_after_doing() {
  if [ "${HOOK_NAME:-}" = "after_doing" ]; then
    local snapshot _tid _base_candidate
    # (D127) Target the task id from the /complete URL, not the env cache, so a
    # stale TASK_ID from a hidden claim response cannot route the diff to the
    # wrong task. Fall back to the env-cache TASK_ID only if the URL carries no id.
    # (D226) Resolved BEFORE the base is chosen — the base now depends on which
    # task is completing, which it did not when this ran after the resolution.
    _tid=$(task_id_from_command "${COMMAND:-}")
    [ -n "$_tid" ] || _tid="${TASK_ID:-}"

    # (W2993) A task that needs no review sends no diff: no base resolution,
    # no capture, no snapshot file, no PUT and no upload-state record. The
    # attribution records below (owned set, head ref) still run, because an
    # outer task completing later subtracts this window using them and they
    # carry no diff.
    local _skip_diff=false
    if task_skips_diff_upload "$_tid"; then
      _skip_diff=true
    fi

    # (D142) Run the base through the trust guard ONCE per process and
    # memoize the judgment. The refresh call runs AFTER the section's
    # commands — an ## after_doing that pushes the default branch moves
    # origin/main to HEAD, which would make a CORRECT base look like a
    # strict ancestor of the branch point and recompute it to HEAD (empty
    # snapshot overwriting the good early upload). The early pre-command
    # resolution sees the pre-push origin refs, so it is the authoritative
    # judgment for the whole task window. The subshell cd anchors git to the
    # project repo (the empty-section path reaches here without
    # run_stride_section's cd); the guard's recompute notice stays on stderr
    # so it reaches the hook output instead of being swallowed by the
    # capture call's 2>/dev/null.
    if [ "$_skip_diff" != "true" ] && [ "${SNAP_BASE_RESOLVED_DONE:-false}" != "true" ]; then
      # (D226) Pick the anchor for THIS task first. A refusal (the shared base
      # demonstrably belongs to another task) short-circuits capture entirely:
      # an empty snapshot is a valid shape, another task's diff is not.
      if _base_candidate=$(select_task_snapshot_base "$_tid"); then
        SNAP_BASE_RESOLVED=$( (cd "$PROJECT_DIR" 2>/dev/null && resolve_snapshot_base "$_base_candidate") || printf '%s' "$_base_candidate")
        SNAP_BASE_REFUSED=false
        # (D236) Commits made by tasks that claimed and completed INSIDE this
        # task's window are not this task's work. Empty means nothing to
        # subtract, and the ordinary single-base path runs unchanged.
        SNAP_OWN_RANGES=$( (cd "$PROJECT_DIR" 2>/dev/null && attributed_commit_ranges "$SNAP_BASE_RESOLVED" "$_tid") || printf '')
      else
        SNAP_BASE_RESOLVED=""
        SNAP_BASE_REFUSED=true
      fi
      SNAP_BASE_RESOLVED_DONE=true
    fi
    # (D255) Record what this task's OWN after_doing loop authored — once per
    # completion, and only when run_stride_section actually ran the loop (the
    # empty-section/plugin-mode path never sets the flag, so it records nothing
    # and stays byte-identical). '' is recorded deliberately: "ran and authored
    # nothing" is a fact, distinct from no-record — though consumers currently
    # treat both as fallback (see attributed_commit_ranges). Written BEFORE the
    # capture so the before_review self-heal on this same completion reads the
    # fresh record, and gated on SNAP_OWNED_RECORDED so the pre-loop early call
    # can never consume a stale record from a previous completion of this id.
    if [ "${SNAP_OWNED_LOOP_RAN:-false}" = "true" ] && [ "${SNAP_OWNED_RECORDED:-false}" != "true" ]; then
      SNAP_OWNED_SET=$(compute_owned_set "${SNAP_OWNED_H0:-}" "${SNAP_OWNED_H1:-}")
      record_task_owned "$_tid" "$SNAP_OWNED_SET"
      SNAP_OWNED_RECORDED=true
    fi
    # (W2993) The no-review exit. A snapshot left by an earlier attempt is
    # removed too, so nothing in the working tree still holds this diff.
    if [ "$_skip_diff" = "true" ]; then
      rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
      record_task_head_ref "$_tid"
      return 0
    fi
    # (D273) The narrowing verdict this capture reaches, persisted below so the
    # before_review self-heal REPLAYS it instead of re-deriving it against
    # retry-time state. Default "no": every path that never reaches the
    # narrowing branch — a refusal, no owned record, an empty owned range —
    # captured wide, and wide is also the value a tampered or unreadable line
    # must degrade to.
    local _narrowed=no
    # (D273) Stamp the SAFE default before the capture runs, not just the real
    # verdict after it — the same write-before-capture guarantee record_task_owned
    # takes above, and for the same reason. Without it a completion killed
    # inside capture_changed_files (exactly what the self-heal exists for) can
    # leave a PREVIOUS window's `yes` on record for the retry to replay,
    # narrowing a window whose verdict was never computed. That is reachable on
    # the unproven-claim path, where the self-filter at claim has no owner id to
    # work from — so it must be closed here, where no id is needed. A kill
    # anywhere in the capture now leaves `no`, the wide answer.
    record_task_narrowed "$_tid" "$_narrowed"
    if [ "${SNAP_BASE_REFUSED:-false}" = "true" ]; then
      snapshot='[]'
    else
      # (D255) When this completion's own loop authored commits, its committed
      # contribution is exactly that delta plus the uncommitted working tree —
      # commits in base..H0 (an outer task's mid-window work, or this task's
      # own pre-hook manual commits) fall out. (D271) That trade is safe ONLY
      # while some OTHER task's window is still open: a nested task's dropped
      # commits fall back into the enclosing task's later snapshot — the
      # documented over-report, pinned by 23u/23w. An OUTERMOST task has no
      # absorber, so the same narrowing silently under-reported its own manual
      # mid-task commits (worst observed: a 22-child outer whose snapshot was
      # only the junk its after_doing swept, its real deliverable missing).
      # With no other open window the owned range is instead UNIONED with the
      # task's attributed ranges: SNAP_OWN_RANGES was computed BEFORE the loop
      # ran, so the loop's own commits are in no attributed range and are no
      # longer uncommitted by capture time — replacing the narrowing with the
      # attributed ranges alone would trade losing the manual commits for
      # losing the sweep's. When there are no attributed ranges at all (no
      # other windows recorded), _cap_ranges stays empty and the plain
      # base..working-tree diff already covers both.
      local _cap_ranges
      _cap_ranges="${SNAP_OWN_RANGES:-}"
      if [ "${SNAP_OWNED_RECORDED:-false}" = "true" ] \
        && [ -n "${SNAP_OWNED_SET:-}" ] \
        && [ "${SNAP_OWNED_SET:-}" != "$STRIDE_OWNED_OVERFLOW" ]; then
        local _owned_range
        _owned_range=$(owned_set_to_range "${SNAP_OWNED_SET:-}")
        if [ -n "$_owned_range" ]; then
          if another_open_window_exists "$_tid"; then
            _cap_ranges="$_owned_range"
            _narrowed=yes
          elif [ -n "$_cap_ranges" ]; then
            _cap_ranges="${_cap_ranges}"$'\n'"${_owned_range}"
          fi
        fi
      fi
      snapshot=$(capture_changed_files "${SNAP_BASE_RESOLVED:-}" "$_cap_ranges" 2>/dev/null || printf '[]')
    fi
    # (D600) Not written means nothing to send: what a link of that name points at
    # is never read as the diff.
    printf '%s\n' "$snapshot" | stride_state_write "$PROJECT_DIR/.stride-changed-files.json" \
      || rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
    # (D236) Stamp where THIS task's commits stop, so an outer task completing
    # later can subtract this window. Written after the capture so it records
    # the HEAD the snapshot was actually taken against.
    record_task_head_ref "$_tid"
    # (D273) Stamp the verdict this capture reached, next to the head it was
    # taken against and BEFORE any PUT is attempted — so the before_review
    # self-heal replays it however the PUT goes, and whatever another agent's
    # completion does to the shared state file in the gap.
    record_task_narrowed "$_tid" "$_narrowed"

    # No-op silently if any prerequisite is missing — preserves the on-disk
    # snapshot for legacy --argjson cf consumers.
    if [ "${HAS_JQ:-false}" = "true" ] && command -v curl > /dev/null 2>&1 && [ -n "$_tid" ]; then
      local _api_base _token
      _api_base=$(stride_heartbeat_auth_url)
      _token=$(stride_heartbeat_auth_token)
      if [ -n "$_api_base" ] && [ -n "$_token" ]; then
        # Upload via the shared D61 transport-envelope helper.
        local _http_code
        _http_code=$(upload_changed_files_snapshot "$_tid" "$_api_base" "$_token")
        # (W1094) Record the outcome after EVERY PUT attempt so the
        # before_review self-heal can verify it on a fresh timeout budget.
        # A skipped PUT (missing preconditions) deliberately writes nothing:
        # missing state means "no healthy upload on record" and the retry
        # re-checks the same preconditions itself. (D142) The resolved base
        # rides along so the self-heal reuses this task window's judgment.
        record_diff_upload_state "$_tid" "$_http_code" "${SNAP_BASE_RESOLVED:-}"
        # (D273) Persist the narrowing verdict alongside the base, appended
        # after the truncating write the same way refused_base is. The base
        # alone was never enough: the self-heal re-DERIVED the D255 outermost
        # gate at retry time, so a completion landing in the gap between a
        # failed PUT and before_review could flip another_open_window_exists
        # and let the retry upload a WIDE snapshot over this narrowed one —
        # one commit then attributed to two tasks. A decision reached at
        # capture time is a fact about THIS capture; re-deriving it later asks
        # a different question and gets a different answer.
        printf 'narrowed=%s\n' "$_narrowed" | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
        # (D226) A refusal is durable, not just a line on stderr that scrolls
        # away — the same reasoning as W1658's unresolved marker. It also stops
        # the before_review self-heal from re-capturing against the foreign
        # base and quietly undoing the refusal on its fresh budget.
        if [ "${SNAP_BASE_REFUSED:-false}" = "true" ]; then
          printf 'refused_base=yes\n' | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
        fi
      fi
    fi
  fi
}

# (D142) Rewrite TASK_BASE_REF — and re-record the dirty baseline — AFTER the
# ## before_doing section has run. The section's `git pull` moves HEAD, so a
# base captured before it anchors the after_doing diff at the PRE-pull commit
# and the snapshot spans another clone's pulled work (the D132/W1678
# incident). Called from the main flow right after run_stride_section returns
# for the before_doing route, regardless of the section's exit code (the
# claim already succeeded — PostToolUse cannot veto it, and a partially-run
# section still leaves HEAD more accurate than the pre-pull value) and with
# no jq dependency (the identity refresh is jq-gated; this must not be).
# Skips silently when HEAD is unresolvable (not a git repo) — the pre-section
# strip already removed any inherited TASK_BASE_REF in that case.
finalize_before_doing() {
  [ "${HOOK_NAME:-}" = "before_doing" ] || return 0
  local _base_ref _preserved _records _owner _key _tmp_cache
  _base_ref=$( (cd "$PROJECT_DIR" && git rev-parse HEAD) 2>/dev/null || true)
  [ -n "$_base_ref" ] || return 0
  # TASK_BASE_REF_TRUSTED marks a base written by THIS post-before_doing
  # capture: it is the task branch point by construction, so the trust
  # guard's branch-point rule (rule 3) does not second-guess it — a workflow
  # that pushes its own task commits before completing would otherwise make
  # a correct base look like it predates the branch point. Inherited caches
  # (older plugin, previous session) lack the marker and get the full guard.
  # (D226) The shared keys are rewritten as before, but an owner stamp and a
  # per-task record ride alongside so a later NESTED claim cannot make this
  # task's anchor unrecoverable. Earlier tasks' records are carried across
  # untouched — that is what lets the OUTER task keep its own base — and
  # capped so the cache cannot grow without bound over a long-lived checkout.
  # (D226) Ownership is stamped ONLY when this claim parsed its own identity.
  # On the unparsed path TASK_ID still holds the PREVIOUS task's id, so
  # stamping would overwrite that task's record with this claim's HEAD and
  # then vouch for it — a matching owner that silently defeats the refusal.
  # Writing neither leaves the outer task's record intact and correct, and the
  # nested task falls back to the shared base, which is genuinely its own.
  # Stamped from the id the gate VALIDATED, never from the sourced TASK_ID —
  # see the gate's own comment. A failed cache write then costs the identity
  # refresh but can never desynchronize the stamp from the base it vouches for.
  _owner=""
  _key=""
  if [ "${TASK_IDENTITY_REFRESHED:-0}" = "1" ]; then
    _owner="${TASK_OWNER_ID:-}"
    [ -n "$_owner" ] && _key=$(task_base_ref_key "$_owner")
    [ -n "$_key" ] || _owner=""
  fi
  # (D273) TASK_BASE_AT_ is dropped here and re-emitted below for exactly the
  # windows the selector keeps, so a stamp can never outlive the base it dates.
  # TASK_NARROWED_ is dropped and NOT re-emitted: a claim opens a new window,
  # and a verdict from a previous completion must not survive into it — the
  # same reasoning that clears .stride-diff-upload-state at claim time.
  # (D288) awk, not grep, for the reason set out above drop_cache_key: a grep
  # that refuses to read a cache carrying a byte >= 0x80 returns nothing here,
  # and this set is what carries GOAL_*, BOARD_* and TASK_DESCRIPTION across a
  # claim. The patterns are the same ones, one per line, in the same order -
  # TRUSTED/OWNER/UNPROVEN stay spelled out even though the generic
  # TASK_BASE_REF_ rule already covers them, exactly as the grep spelled them.
  # (D288) A filter that could not read the cache is NOT an empty preserved
  # set. Treated as one, this site would omit GOAL_*, BOARD_* and
  # TASK_DESCRIPTION and commit the result at exit 0 - the same silent loss,
  # one tool along. Routed into the existing _rebuild_ok sentinel below, whose
  # contract is already "the previous cache stands, untouched".
  local _preserved_failed=0
  if ! _preserved=$(drop_task_window_records); then
    _preserved=""
    _preserved_failed=1
  fi
  # (D268) The cap keeps a long-lived checkout from growing the cache without
  # bound — but the old per-family `tail` dropped the OLDEST record, which is
  # structurally the still-open OUTER task's own anchor, and at 20 nested
  # completions the outer uploaded an empty snapshot for its real work. The
  # pre-D268 comment's safety argument (evicted task falls through to the
  # shared base, finds an owner stamp naming a different task, and REFUSES
  # loudly — no-diff, never wrong-diff) was written for OTHER tasks' records
  # and still holds as the degrade for the pathological cases; it was never an
  # argument for evicting a live window's anchor. Eviction is now per-window
  # and open-window-aware — see select_kept_window_records for the decided
  # policy: open windows pinned outright (D274 — no count cap can tell a live
  # enclosing outer from an abandoned claim, so a liveness sweep above the
  # threshold is the aging bound instead), closed windows inside a live
  # outer's window all kept (evicting one would
  # be a wrong-diff, the outer absorbing that nested task's commits), older
  # closed windows capped at 20, and head/owned records live and die with
  # their base so the cap can never leave a half-bounded window. The refusal
  # path in select_task_snapshot_base is untouched.
  # (D287 r2) A parse failure means "do not rebuild", not "rebuild with nothing".
  local _rebuild_ok=1
  [ "$_preserved_failed" = 1 ] && _rebuild_ok=0
  _records=$(select_kept_window_records "$_key") || { _records=""; _rebuild_ok=0; }
  # (D255) A claim opens a fresh window for this task: its own owned record
  # from a PREVIOUS completion must not survive into it. Other tasks' records
  # pass through untouched (they are the whole point). Unproven claims (no
  # validated owner) cannot name their record and leave it — the completion's
  # own re-record overwrites it before capture on the normal path. With $_key
  # reserved above the selector already drops this task's whole previous
  # window (base, head, owned together); this filter remains for the unproven
  # path where no key could be reserved.
  local _owned_self_key=""
  [ -n "$_owner" ] && _owned_self_key=$(task_owned_key "$_owner")
  if [ -n "$_owned_self_key" ]; then
    _records=$(printf '%s\n' "$_records" | grep -v -e "^${_owned_self_key}=" || true)
  fi
  # (D273) Carry each KEPT window's claim-time stamp forward. This is not a
  # change to eviction policy and deliberately not part of
  # select_kept_window_records — which windows survive is decided there and
  # read here; a new family simply follows that decision instead of being
  # silently erased by the rebuild. Without this the stamps vanish at the next
  # claim, every surviving window reads as unstamped, and the predicate would
  # retire live windows wholesale.
  local _at_lines="" _rec_line _rec_id _rec_key _rec_stamp _at_key _at_now _narrowed_self_key
  while IFS= read -r _rec_line; do
    case "$_rec_line" in
      TASK_BASE_REF_*) : ;;
      *) continue ;;
    esac
    _rec_id="${_rec_line%%=*}"
    _rec_id="${_rec_id#TASK_BASE_REF_}"
    case "$_rec_id" in
      "" | TRUSTED | OWNER | UNPROVEN) continue ;;
    esac
    # Look each record up through the same sanitizer and the same shape-checked
    # reader every other per-task lookup uses, and RE-EMIT it rather than
    # copying the matched line. Copying a grep hit would promote a forged
    # continuation line to a first-class record that survives the next claim;
    # going through read_task_record means only a well-formed record is ever
    # carried, and sq_escape re-normalizes it on the way out.
    _rec_key=$(task_base_at_key "$_rec_id")
    if [ -n "$_rec_key" ] && _rec_stamp=$(read_task_record "$_rec_key"); then
      [ -n "$_rec_stamp" ] && _at_lines="${_at_lines}${_rec_key}=$(sq_escape "$_rec_stamp")"$'\n'
    fi
    # (D273) The narrowing verdict travels with its window too. Dropping the
    # whole family at claim looked right — a claim opens a new window, so a
    # stale verdict must not survive into it — but that reasoning is about the
    # CLAIMING task's own record, and applying it to every task destroyed the
    # verdict of any OTHER task still waiting to self-heal. An exploratory
    # session drove it: one unrelated claim between a failed PUT and
    # before_review left the retry with no verdict on either carrier (the state
    # file is separately rm'd at claim), so it re-derived the D255 gate — the
    # exact question this fix exists to stop it re-asking — and narrowed a
    # snapshot that had captured wide, orphaning two real commits into no
    # task's diff at all. Self's own record is dropped below, the same way
    # self's owned record is.
    _rec_key=$(task_narrowed_key "$_rec_id")
    if [ -n "$_rec_key" ] && _rec_stamp=$(read_task_record "$_rec_key"); then
      _at_lines="${_at_lines}${_rec_key}=$(sq_escape "$_rec_stamp")"$'\n'
    fi
  done <<< "$_records"
  # (D273) Self's verdict belongs to the window this claim replaces. The
  # reserve above already drops self's whole window from $_records on the
  # proven path, and this mirrors _owned_self_key for the rest.
  #
  # The UNPROVEN path keeps self's stale verdict, and that is a deliberate
  # trade rather than an oversight. With no validated owner there is no id this
  # can trust, and filtering on an unvalidated one would drop ANOTHER task's
  # verdict — the exact data-loss shape this whole carry-forward exists to
  # close, swapped for a much narrower one. The residue is only readable by a
  # completion that reaches before_review's self-heal without
  # finalize_after_doing having run (killed between the pre and post phases),
  # and only alongside an equally stale TASK_OWNED_ record, whose survival on
  # this same path is the pre-existing D255 trade. Before D273 that corner
  # re-derived and could narrow too, so this widens an already-unsound
  # configuration rather than opening a new class.
  if [ -n "$_owner" ]; then
    _narrowed_self_key=$(task_narrowed_key "$_owner")
    if [ -n "$_narrowed_self_key" ]; then
      _at_lines=$(printf '%s' "$_at_lines" | grep -v -e "^${_narrowed_self_key}=" || true)
      [ -n "$_at_lines" ] && _at_lines="${_at_lines}"$'\n'
    fi
  fi
  # (D226) Atomic, via the shared writer. A true race still loses one task's
  # record (last writer wins) — which degrades to a REFUSAL rather than a
  # wrong diff, since the surviving owner stamp will name someone else — but
  # no reader can observe a partial file.
  if [ "$_rebuild_ok" = 0 ]; then
    # (D287 r2) The previous cache stands, untouched. Skipping this rewrite is
    # the same failure contract write_env_cache already keeps, and it is the
    # only branch that does not erase live window anchors.
    printf 'stride-hook: skipping the env-cache rebuild; the previous cache is kept intact\n' >&2
    return 0
  fi
  {
    [ -n "$_preserved" ] && printf '%s\n' "$_preserved"
    [ -n "$_records" ] && printf '%s\n' "$_records"
    [ -n "$_at_lines" ] && printf '%s' "$_at_lines"
    echo "TASK_BASE_REF=$(sq_escape "$_base_ref")"
    echo "TASK_BASE_REF_TRUSTED='1'"
    if [ -n "$_owner" ]; then
      echo "TASK_BASE_REF_OWNER=$(sq_escape "$_owner")"
      echo "$_key=$(sq_escape "$_base_ref")"
      # (D273) Stamp this window's open time next to the base it dates, from
      # the same validated owner id. An unstampable clock leaves no line,
      # which the predicate reads as dead — the safe direction.
      _at_key=$(task_base_at_key "$_owner")
      _at_now=$(date +%s 2>/dev/null || printf '')
      case "$_at_now" in
        '' | *[!0-9]*) : ;;
        *) [ -n "$_at_key" ] && echo "$_at_key=$(sq_escape "$_at_now")" ;;
      esac
    else
      # Marks a base this version wrote without being able to prove its owner,
      # so a later completion can tell it apart from a pre-fix cache.
      echo "TASK_BASE_REF_UNPROVEN='1'"
    fi
  } | write_env_cache || true
  export TASK_BASE_REF="$_base_ref"
  export TASK_BASE_REF_TRUSTED="1"
  if [ -n "$_owner" ]; then
    export TASK_BASE_REF_OWNER="$_owner"
    export "$_key=$_base_ref"
    unset TASK_BASE_REF_UNPROVEN
  else
    export TASK_BASE_REF_UNPROVEN="1"
    unset TASK_BASE_REF_OWNER
  fi
  # (W1457→D142) The dirty baseline moves with the base capture: post-pull
  # paths hashed against the post-pull base, so the exclusion set and the
  # diff anchor can never disagree.
  record_dirty_baseline "$_base_ref"
  return 0
}

# --- (W1094) Self-heal for the changed_files upload ---
# The after_doing gate can burn the whole 600s hook budget, killing the
# process before or during the snapshot PUT — or the PUT itself returned
# non-2xx. before_review (PostToolUse on the same completion curl) runs on a
# FRESH budget, so it verifies the recorded outcome and re-captures +
# re-PUTs when no healthy upload is on record for the current task.
# Best-effort: never returns non-zero, and never touches the snapshot file
# unless a retry PUT is actually possible (preserves the on-disk snapshot
# for degraded environments and legacy consumers).
self_heal_changed_files_upload() {
  [ "${HOOK_NAME:-}" = "before_review" ] || return 0
  # (W2993) A no-review task never uploads, so there is nothing to heal — and
  # without the gate below the missing state file (after_doing skipped the PUT
  # on purpose) would read as a failed upload and send the diff here instead.
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  command -v curl > /dev/null 2>&1 || return 0

  # (D127) Prefer the task id from the /complete URL over the env-cache TASK_ID
  # so the self-heal re-PUTs to the CORRECT task even when a hidden claim left a
  # stale TASK_ID behind. Fall back to the env cache only if the URL has no id.
  local _tid
  _tid=$(task_id_from_command "${COMMAND:-}")
  [ -n "$_tid" ] || _tid="${TASK_ID:-}"
  [ -n "$_tid" ] || return 0
  # (W2993) Checked once the target task is known, so a flag that belongs to
  # another task never suppresses this one's heal.
  task_skips_diff_upload "$_tid" && return 0

  # Healthy 2xx recorded for THIS task → do not re-upload (snapshot
  # semantics anchor at after_doing time; avoid pointless API load).
  # Missing file, different task id, or non-2xx/empty code → retry.
  local _state_file="$PROJECT_DIR/.stride-diff-upload-state"
  local _state_task="" _state_code="" _state_base="" _state_narrowed=""
  if [ -f "$_state_file" ]; then
    _state_task=$(grep '^task_id=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    _state_code=$(grep '^http_code=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    _state_base=$(grep '^base=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    # (D273) The capture-time narrowing verdict, read on the same terms as the
    # base: only a record for THIS task may speak for this capture.
    if [ "$_state_task" = "$_tid" ]; then
      _state_narrowed=$(grep '^narrowed=' "$_state_file" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    fi
  fi
  if [ "$_state_task" = "$_tid" ]; then
    case "$_state_code" in
      2*) return 0 ;;
    esac
  fi

  # Resolve credentials BEFORE overwriting the snapshot — when no PUT is
  # possible the stale on-disk snapshot must be left untouched.
  local _api_base _token
  _api_base=$(stride_heartbeat_auth_url)
  _token=$(stride_heartbeat_auth_token)
  if [ -z "$_api_base" ] || [ -z "$_token" ]; then
    return 0
  fi

  # Re-capture against the claim-time base ref. The subshell cd anchors git
  # to the project repo without disturbing the main script's cwd (the
  # before_review section's own `cd "$PROJECT_DIR"` has not run yet).
  # (D142) Prefer the base finalize_after_doing resolved and persisted for
  # THIS task — re-resolving here would re-judge against origin refs the
  # after_doing section's own `git push` may have moved (a correct base
  # would look stale and recompute to HEAD, emptying the snapshot). Only
  # when no persisted judgment exists (process killed before any PUT) run
  # the trust guard fresh — the retry must never resurrect a stale base the
  # primary capture would have refused.
  local _snapshot _http_code _snap_base _sel _own_ranges="" _refused=false
  if [ "$_state_task" = "$_tid" ] && [ -n "$_state_base" ]; then
    _snap_base="$_state_base"
  elif _sel=$(select_task_snapshot_base "$_tid"); then
    # (D226) Same per-task anchor selection as the primary capture. Without
    # this the retry would re-derive the shared TASK_BASE_REF and re-upload
    # the very diff the primary capture refused — on a fresh budget, after
    # the refusal notice had already scrolled past.
    _snap_base=$( (cd "$PROJECT_DIR" 2>/dev/null && resolve_snapshot_base "$_sel") || printf '%s' "$_sel")
  else
    _snap_base=""
    _refused=true
  fi
  # (D236) Attribution belongs to EVERY non-refused path, not just the
  # base-selection branch. Computing it inside the `elif` missed the
  # persisted-base branch above — which is the branch actually taken whenever
  # the primary PUT failed and left state on disk, i.e. exactly when this
  # self-heal runs. The retry then re-captured base..working-tree and
  # re-uploaded the over-collected snapshot OVER the narrowed one, silently
  # undoing this whole fix; last write wins on the server. Review reproduced
  # it with a curl stub returning 500.
  if [ "$_refused" != "true" ]; then
    _own_ranges=$( (cd "$PROJECT_DIR" 2>/dev/null && attributed_commit_ranges "$_snap_base" "$_tid") || printf '')
  fi
  # (D255) Same owned-set override as the primary capture: without it a failed
  # PUT would let the retry re-upload the base-wide snapshot OVER the narrowed
  # one (the exact D236 last-write-wins geometry this self-heal already guards
  # for attribution). The record was written by finalize_after_doing before any
  # PUT was attempted, so it is on disk whenever this retry runs after a
  # recorded loop; a completion killed before the record falls back cleanly.
  # (D271) And the same outermost gate as the primary capture: without it the
  # retry would re-narrow and upload the under-reporting snapshot OVER the
  # wide one the primary capture just took — the same last-write-wins shape,
  # in the opposite direction. Self's own window is closed by now (the head
  # was recorded before the primary PUT); the predicate excludes self, so for
  # a single sequential agent it answers as it did at capture time. When
  # ANOTHER completion lands in the gap between the failed PUT and this retry
  # (multi-agent on one checkout), the answer can shift and the retry's
  # judgment diverges from the primary's — over-report direction on the
  # demonstrated open-to-closed flip.
  # (D273) That divergence is now closed from the other end: the primary
  # capture PERSISTS its verdict and this retry replays it, so the retry
  # answers the question the capture answered rather than re-asking it of
  # retry-time state. Only the D255 narrowing verdict is replayed —
  # attribution above stays re-derived on purpose, because the retry's wide
  # path covers the sweep commit without the primary's union logic.
  local _owned_rec _owned_range _retry_narrowed=no
  if [ "$_refused" != "true" ] && _owned_rec=$(task_owned_for "$_tid"); then
    if [ -n "$_owned_rec" ] && [ "$_owned_rec" != "$STRIDE_OWNED_OVERFLOW" ] \
      && replay_narrowing_decision "$(resolve_capture_narrowing "$_tid" "$_state_narrowed")" "$_tid"; then
      _owned_range=$(owned_set_to_range "$_owned_rec")
      if [ -n "$_owned_range" ]; then
        _own_ranges="$_owned_range"
        _retry_narrowed=yes
      fi
    fi
  fi
  if [ "$_refused" = "true" ]; then
    _snapshot='[]'
  else
    _snapshot=$( (cd "$PROJECT_DIR" && capture_changed_files "$_snap_base" "${_own_ranges:-}") 2>/dev/null || printf '[]')
  fi
  # (D600) Not written means nothing to send: what a link of that name points at
  # is never read as the diff.
  printf '%s\n' "$_snapshot" | stride_state_write "$PROJECT_DIR/.stride-changed-files.json" \
    || rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  _http_code=$(upload_changed_files_snapshot "$_tid" "$_api_base" "$_token")
  record_diff_upload_state "$_tid" "$_http_code" "$_snap_base"
  # (D273) Same truncation reasoning as the refusal stamp below: re-record the
  # verdict THIS upload actually captured under, so the durable record still
  # describes the snapshot the server now holds. BOTH carriers are updated, not
  # just the state file — resolve_capture_narrowing prefers the per-task
  # record, so leaving that one stale would make the durable claim true of the
  # file a human reads and false of the one the code reads. They can genuinely
  # diverge: _retry_narrowed is yes only when owned_set_to_range resolved, so a
  # replayed yes whose range comes back empty uploads wide.
  printf 'narrowed=%s\n' "$_retry_narrowed" | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
  record_task_narrowed "$_tid" "$_retry_narrowed"
  # (D226) record_diff_upload_state TRUNCATES the state file, so a refusal
  # that reaches the retry must be re-stamped or the durable record is erased
  # by the very path that most needs it on file.
  if [ "$_refused" = "true" ]; then
    printf 'refused_base=yes\n' | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
  fi
  # (W1658) before_review is the LAST retry. If it still did not land, the diff
  # is definitively lost for this task — surface it LOUDLY (distinct from the
  # per-attempt warning in upload_changed_files_snapshot) and mark the state file
  # unresolved so the failure is actionable and never silently swallowed. A later
  # successful PUT overwrites the state file, clearing the mark.
  case "$_http_code" in
    2*) : ;;
    *)
      printf 'stride-hook: CHANGED_FILES UPLOAD UNRESOLVED for task %s (HTTP %s) after the before_review retry — the review will show NO file diffs. Re-run the changed_files PUT to recover.\n' \
        "$_tid" "$_http_code" >&2
      printf 'unresolved=yes\n' | stride_state_append "$PROJECT_DIR/.stride-diff-upload-state" || true
      ;;
  esac
  return 0
}

# --- Per-hook command timeouts (W1454) ---
# parser.md's budget table is the contract: 600s for every section (D229 —
# a hang detector, not a performance gate). The budget is
# per SECTION (wall clock across all its commands), not per command — each
# command is wrapped with the REMAINING budget so a section can never exceed
# its table value regardless of command count, keeping every inner budget
# under the 900s hooks.json outer ceiling.

# Documented per-section budget in seconds.
default_budget_for_section() {
  # (D229) These are HANG DETECTORS, not performance gates. A developer's
  # .stride.md commands are theirs; the executor must never kill one for being
  # slow. Sized well above every measured legitimate run — cold before_doing
  # 80s, cold after_doing 138s (200s+ with --cover), and ~1.9x that again under
  # concurrent load — so only a genuinely stuck command trips them.
  case "$1" in
    *) printf '600' ;;
  esac
}

# Server-supplied timeout (milliseconds) for the named hook entry — jq
# sibling of extract_hook_env, selecting `.timeout` instead of `.env`.
# No jq or no payload → prints nothing (documented defaults apply),
# mirroring extract_hook_env's jq-gated no-fallback design.
extract_hook_timeout_ms() {
  local _payload="$1" _name="$2"
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "$_payload" ] || return 0
  printf '%s' "$_payload" | jq -r --arg name "$_name" '
    ((.hooks // []) + (if (has("hook") and (.hook | type == "object")) then [.hook] else [] end)
     | map(select(type == "object" and .name == $name))
     | (first // {}) | .timeout
    ) | select(type == "number") | floor
  ' 2>/dev/null || true
}

# Resolve the section budget in seconds. Precedence:
#   STRIDE_HOOK_TIMEOUT_OVERRIDE (integer seconds; test/ops escape hatch)
#   > server hook-entry timeout (ms, rounded up to whole seconds)
#   > documented default.
# Clamped to 890s so no inner budget can reach the 900s hooks.json outer
# ceiling (dormant for spec-compliant 600s server values). after_doing
# runs at PRE phase — no tool_response exists yet, so it always resolves
# to the documented 600s default.
resolve_section_budget() {
  local _section="$1" _budget="" _ms=""
  if [[ "${STRIDE_HOOK_TIMEOUT_OVERRIDE:-}" =~ ^[0-9]+$ ]] && [ "${STRIDE_HOOK_TIMEOUT_OVERRIDE}" -gt 0 ]; then
    _budget="$STRIDE_HOOK_TIMEOUT_OVERRIDE"
  else
    _ms=$(extract_hook_timeout_ms "${RESPONSE_PAYLOAD:-}" "$_section")
    if [[ "$_ms" =~ ^[0-9]+$ ]] && [ "$_ms" -gt 0 ]; then
      _budget=$(( (_ms + 999) / 1000 ))
    fi
  fi
  [ -z "$_budget" ] && _budget=$(default_budget_for_section "$_section")
  [ "$_budget" -gt 890 ] && _budget=890
  printf '%s' "$_budget"
}

# (W1456) Shell-semantics line-continuation check. Returns 0 when the
# LOGICAL line ends in a backslash that escapes the newline — i.e. the
# backslash is unescaped and not inside single quotes. Mirrors real shell
# rules: outside quotes and inside double quotes, backslash-newline is a
# continuation; inside single quotes a backslash is a literal character;
# `\\` at end of line is an escaped backslash, not a continuation. Callers
# pass the accumulated logical line so quote state carries across joins.
line_continues() {
  # NOTE: _len must be declared in a SEPARATE local statement — the words
  # of a single `local a=$1 b=${#a}` command are expanded before any
  # assignment lands, so ${#_line} would read the (unset) outer variable
  # and abort under `set -u`.
  local _line="$1"
  local _i=0 _len=${#_line} _state="none" _c
  while [ "$_i" -lt "$_len" ]; do
    _c="${_line:_i:1}"
    if [ "$_state" = "single" ]; then
      [ "$_c" = "'" ] && _state="none"
      _i=$((_i + 1))
    elif [ "$_c" = "\\" ]; then
      # Backslash escapes the next char; with no next char it escapes the
      # newline — that IS the continuation marker.
      [ $((_i + 1)) -eq "$_len" ] && return 0
      _i=$((_i + 2))
    elif [ "$_state" = "double" ]; then
      [ "$_c" = '"' ] && _state="none"
      _i=$((_i + 1))
    else
      case "$_c" in
        "'") _state="single" ;;
        '"') _state="double" ;;
      esac
      _i=$((_i + 1))
    fi
  done
  return 1
}


# Probe for a usable timeout utility once and cache the answer.
# STRIDE_HOOK_TIMEOUT_TOOL forces the choice for tests: timeout|gtimeout|none
# ("none" selects the built-in watchdog). The probe is functional (-k needs
# GNU/FreeBSD semantics), so a BusyBox `timeout` lacking -k falls through.
STRIDE_TIMEOUT_TOOL_RESOLVED=""
resolve_timeout_tool() {
  if [ -z "$STRIDE_TIMEOUT_TOOL_RESOLVED" ]; then
    case "${STRIDE_HOOK_TIMEOUT_TOOL:-}" in
      none)             STRIDE_TIMEOUT_TOOL_RESOLVED="watchdog" ;;
      timeout|gtimeout) STRIDE_TIMEOUT_TOOL_RESOLVED="${STRIDE_HOOK_TIMEOUT_TOOL}" ;;
      *)
        if command -v timeout >/dev/null 2>&1 && timeout -k 1 1 true >/dev/null 2>&1; then
          STRIDE_TIMEOUT_TOOL_RESOLVED="timeout"
        elif command -v gtimeout >/dev/null 2>&1 && gtimeout -k 1 1 true >/dev/null 2>&1; then
          STRIDE_TIMEOUT_TOOL_RESOLVED="gtimeout"
        else
          STRIDE_TIMEOUT_TOOL_RESOLVED="watchdog"
        fi ;;
    esac
  fi
  printf '%s' "$STRIDE_TIMEOUT_TOOL_RESOLVED"
}

# Run one command as a fresh `bash -c` child under a seconds budget. Sets
# RWB_EXIT / RWB_TIMED_OUT for the caller. timeout's default (non
# --foreground) mode runs the child in its own process group and signals the
# whole group, so a hung command's children die with it — the security
# contract for killed hooks. The watchdog fallback (stock macOS: no GNU
# coreutils) gets the same via `set -m` (own pgid for the background job)
# plus kill -- -pgid, TERM then KILL after a 2s grace, synthesizing the
# conventional exit 124.
RWB_EXIT=0
RWB_TIMED_OUT=false
run_with_budget() {
  local _secs="$1" _out="$2" _err="$3" _cmd="$4" _tool _pid _deadline
  RWB_TIMED_OUT=false
  _tool=$(resolve_timeout_tool)
  if [ "$_tool" = "timeout" ] || [ "$_tool" = "gtimeout" ]; then
    "$_tool" -k 5 "$_secs" bash -c "$_cmd" > "$_out" 2> "$_err" < /dev/null
    RWB_EXIT=$?
    # Known GNU-timeout ambiguity: a command that genuinely exits 124 within
    # budget is indistinguishable from a timeout kill here (the watchdog
    # branch below only flags on actual deadline expiry). Accepted — 124 is
    # the documented timeout convention, so hook commands should not use it.
    [ "$RWB_EXIT" -eq 124 ] && RWB_TIMED_OUT=true
  else
    set -m
    bash -c "$_cmd" > "$_out" 2> "$_err" < /dev/null &
    _pid=$!
    set +m
    _deadline=$(( $(date +%s) + _secs ))
    while kill -0 "$_pid" 2>/dev/null && [ "$(date +%s)" -lt "$_deadline" ]; do
      sleep 0.2
    done
    if kill -0 "$_pid" 2>/dev/null; then
      RWB_TIMED_OUT=true
      kill -TERM -- "-$_pid" 2>/dev/null || kill -TERM "$_pid" 2>/dev/null || true
      sleep 2
      kill -KILL -- "-$_pid" 2>/dev/null || kill -KILL "$_pid" 2>/dev/null || true
    fi
    wait "$_pid" 2>/dev/null
    RWB_EXIT=$?
    [ "$RWB_TIMED_OUT" = "true" ] && RWB_EXIT=124
  fi
}

# --- Parse and execute one .stride.md hook section ---
# Takes a single section name (e.g. "before_doing", "after_goal") and:
#   1. Parses the first `## <section>` block from .stride.md (first-wins,
#      single ```bash fence, identical to the four-hook routes).
#   2. Returns 0 immediately when the section is missing OR the fenced body
#      is empty — back-compat no-op for older .stride.md files.
#   3. Otherwise executes each command sequentially; on the first non-zero
#      exit, emits the structured failed-JSON (or the plain-text fallback
#      when $HAS_JQ=false) and returns 2.
#   4. On all-success, emits the structured success-JSON (jq-only) and
#      returns 0.
# Reuses the global $HAS_JQ, $STRIDE_MD, $PROJECT_DIR, and the file-scope
# `finalize_after_doing` hook (which gates internally on the GLOBAL $HOOK_NAME,
# so calling this for "after_goal" does NOT re-trigger the after_doing snapshot).
# Placed alongside capture_changed_files / finalize_after_doing so tests can
# source the script and invoke the function in isolation.
run_stride_section() {
  local _section="$1"
  local _commands=""
  local _found=0
  local _capture=0
  local _line _heading

  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      "## "*)
        [ "$_found" -eq 1 ] && break
        _heading="${_line#\#\# }"
        _heading="${_heading%"${_heading##*[![:space:]]}"}"
        [ "$_heading" = "$_section" ] && _found=1
        continue
        ;;
    esac
    if [ "$_found" -eq 1 ]; then
      case "$_line" in
        '```bash'*) _capture=1; continue ;;
        '```'*)     [ "$_capture" -eq 1 ] && break; continue ;;
      esac
      [ "$_capture" -eq 1 ] && _commands="${_commands}${_line}
"
    fi
  done < "$STRIDE_MD"

  if [ -z "$_commands" ]; then
    finalize_after_doing
    return 0
  fi

  local _cmd _trimmed
  local _cmd_list _pending
  _cmd_list=()
  _pending=""
  # (W1456) Physical lines are joined into LOGICAL lines first: a line
  # ending in an unquoted, unescaped backslash continues onto the next
  # physical line (the backslash-newline pair is removed, per shell
  # semantics). Trimming and comment/blank skipping apply to logical
  # lines AFTER joining — a `#` on a continuation line is part of the
  # joined command (where the shell treats it as a trailing comment),
  # never a skip. One command per logical line remains the model.
  while IFS= read -r _cmd; do
    _cmd="${_cmd%$'\r'}"
    if [ -n "$_pending" ]; then
      _cmd="${_pending}${_cmd}"
      _pending=""
    else
      # Comments never continue: `#` lexes to end-of-line in shell, so a
      # trailing backslash on a standalone comment line is inert — skip the
      # line here so it cannot swallow the next command. (A `#` on a
      # continuation body line still joins, handled above.)
      case "${_cmd#"${_cmd%%[![:space:]]*}"}" in
        \#*) continue ;;
      esac
    fi
    if line_continues "$_cmd"; then
      _pending="${_cmd%\\}"
      continue
    fi
    _trimmed="${_cmd#"${_cmd%%[![:space:]]*}"}"
    [ -z "$_trimmed" ] && continue
    case "$_trimmed" in \#*) continue ;; esac
    _cmd_list+=("$_trimmed")
  done <<< "$_commands"
  # A trailing backslash on the section's last line: emit the accumulated
  # command with the continuation marker already stripped — never hang or
  # drop it.
  if [ -n "$_pending" ]; then
    _trimmed="${_pending#"${_pending%%[![:space:]]*}"}"
    if [ -n "$_trimmed" ]; then
      case "$_trimmed" in \#*) : ;; *) _cmd_list+=("$_trimmed") ;; esac
    fi
  fi

  if [ ${#_cmd_list[@]} -eq 0 ]; then
    finalize_after_doing
    return 0
  fi

  cd "$PROJECT_DIR"

  # (D255) Anchor the owned-commit delta: HEAD before the first section command
  # runs. after_doing only — after_goal reuses this function and must stay inert.
  if [ "${HOOK_NAME:-}" = "after_doing" ]; then
    SNAP_OWNED_H0=$(git rev-parse HEAD 2>/dev/null || printf '')
  fi

  # Early per-file diff snapshot (W1093) — the after_doing section runs the
  # full quality gate, and the 600s hook timeout can kill this process
  # mid-loop, silently losing the diff upload (how W1092 lost its diffs).
  # Capture and PUT the snapshot BEFORE the first command executes; the
  # post-loop call below is KEPT as a refresh once the gate succeeds. A bare
  # call is safe: finalize_after_doing is idempotent, gates internally on the
  # GLOBAL $HOOK_NAME (so the after_goal reuse of this function stays inert),
  # emits nothing on stdout, and never returns non-zero — a degraded capture
  # still writes a best-effort [] snapshot. Placed after the cd so
  # capture_changed_files diffs $PROJECT_DIR's repo.
  finalize_after_doing

  # (W3280) Before the first command: report the hook outcome as started, when
  # this run reports at all (stride_hook_outcome_start decides). Foreground,
  # bounded, before the section budget starts, and never on this function's
  # stdout, which is the hook's JSON document.
  stride_hook_outcome_start "$_section" < /dev/null > /dev/null 2>&1 || :

  local _completed_file _output_file
  _completed_file=$(mktemp)
  # Parallel to _completed_file: one JSON object per successful command holding
  # its tail-truncated stdout/stderr, slurped into the success JSON's
  # commands_output array (D65). Keeps passing-gate output off fd 2 so Claude
  # Code does not render it under a false "PreToolUse:Bash hook error" label.
  _output_file=$(mktemp)
  local _start_secs _start_ms
  _start_secs=$(date +%s)
  # (W1455) Millisecond wall clock for duration_ms reporting; the seconds
  # clock above stays the budget-bookkeeping source (whole-second math).
  # Warm the time-source cache in THIS shell first — $(now_ms) runs in a
  # subshell, so without this the probe would repeat on every call.
  resolve_time_source > /dev/null
  _start_ms=$(now_ms)
  local _cmd_index=0
  local _cmd_total=${#_cmd_list[@]}
  local _cmd_stdout_file _cmd_stderr_file _cmd_exit _cmd_stdout _cmd_stderr
  local _remaining_file _completed_json _remaining_json _output_json _end_secs _duration _i
  local _section_budget _remaining _elapsed _timed_out
  local _duration_ms _hook_result
  _section_budget=$(resolve_section_budget "$_section")

  for _trimmed in "${_cmd_list[@]}"; do
    # (W3189) A heartbeat between commands, never before the first: no tool
    # call happens while a section runs, so a long after_doing would otherwise
    # look silent. stride_heartbeat_main posts only when the last post is over
    # 60 s old, in the background, and nothing it does reaches this hook's
    # output or exit code.
    if [ "$_cmd_index" -gt 0 ]; then
      stride_heartbeat_main "$_section" < /dev/null > /dev/null 2>&1 || :
    fi
    _cmd_stdout_file=$(mktemp)
    _cmd_stderr_file=$(mktemp)

    _elapsed=$(( $(date +%s) - _start_secs ))
    _remaining=$(( _section_budget - _elapsed ))
    _timed_out=false
    if [ "$_remaining" -le 0 ]; then
      # Earlier commands consumed the whole section budget — do not start.
      _cmd_exit=124
      _timed_out=true
      : > "$_cmd_stdout_file"
      printf '%ss section budget exhausted before this command started\n' \
        "$_section_budget" > "$_cmd_stderr_file"
    else
      # (W1454) Each command runs as a fresh `bash -c` child so it can be
      # killed when the section budget expires. Same-shell eval persistence
      # (cd/vars carrying across .stride.md lines) is intentionally gone —
      # the PowerShell executor never had it, so no cross-platform hook could
      # rely on it — and all documented env (TASK_*, GOAL_*, HOOK_NAME,
      # server hook env) is exported and survives into the child. The old
      # `set +uo pipefail` relaxation is unneeded: the child is a fresh bash
      # with default options.
      run_with_budget "$_remaining" "$_cmd_stdout_file" "$_cmd_stderr_file" "$_trimmed"
      _cmd_exit=$RWB_EXIT
      _timed_out=$RWB_TIMED_OUT
    fi

    if [ "$_cmd_exit" -eq 0 ]; then
      echo "$_trimmed" >> "$_completed_file"
      # Do NOT cat the passing command's output to fd 2: Claude Code renders any
      # hook stderr under a red "PreToolUse:Bash hook error" label even on exit
      # 0 (D65). Instead capture a tail-truncated copy — same -50 cap as the
      # failure path — into _output_file as a JSON object, folded into the
      # success JSON's commands_output array below so agents keep visibility.
      if [ "$HAS_JQ" = "true" ]; then
        _cmd_stdout=$(tail -50 "$_cmd_stdout_file")
        _cmd_stderr=$(tail -50 "$_cmd_stderr_file")
        jq -n \
          --arg command "$_trimmed" \
          --arg stdout "$_cmd_stdout" \
          --arg stderr "$_cmd_stderr" \
          '{command: $command, stdout: $stdout, stderr: $stderr}' >> "$_output_file"
      fi
    else
      _cmd_stdout=$(tail -50 "$_cmd_stdout_file")
      _cmd_stderr=$(tail -50 "$_cmd_stderr_file")
      rm -f "$_cmd_stdout_file" "$_cmd_stderr_file"

      _remaining_file=$(mktemp)
      if [ $((_cmd_index + 1)) -lt $_cmd_total ]; then
        for ((_i = _cmd_index + 1; _i < _cmd_total; _i++)); do
          echo "${_cmd_list[$_i]}" >> "$_remaining_file"
        done
      fi

      # (D234) The duration is computed HERE, before the failure branch emits.
      # Previously it was only computed further down, on the success path — so
      # the one path that emitted a duration was the one whose output the agent
      # cannot read, and the readable path carried none at all.
      _duration_ms=$(( $(now_ms) - _start_ms ))
      [ "$_duration_ms" -lt 0 ] && _duration_ms=0
      # (W3280) The failed outcome goes out before this hook returns its
      # failure: the command line only, never its output.
      stride_hook_outcome_end "$_section" "$_duration_ms" "$_timed_out" "$_trimmed" < /dev/null > /dev/null 2>&1 || :

      if [ "$HAS_JQ" = "true" ]; then
        _completed_json=$(jq -R . < "$_completed_file" | jq -s . 2>/dev/null || echo "[]")
        _remaining_json=$(jq -R . < "$_remaining_file" | jq -s . 2>/dev/null || echo "[]")

        _hook_result=$(jq -n \
          --arg hook "$_section" \
          --argjson duration_ms "$_duration_ms" \
          --arg failed "$_trimmed" \
          --argjson index "$_cmd_index" \
          --argjson exit_code "$_cmd_exit" \
          --argjson timed_out "$_timed_out" \
          --argjson budget "$_section_budget" \
          --arg stdout "$_cmd_stdout" \
          --arg stderr "$_cmd_stderr" \
          --argjson completed "$_completed_json" \
          --argjson remaining "$_remaining_json" \
          '{
            hook: $hook,
            status: "failed",
            failed_command: $failed,
            command_index: $index,
            exit_code: $exit_code,
            timed_out: $timed_out,
            budget_seconds: $budget,
            stdout: $stdout,
            stderr: $stderr,
            commands_completed: $completed,
            commands_remaining: $remaining,
            duration_ms: $duration_ms
          }')
        write_hook_result "$_section" "$_hook_result"
        printf '%s\n' "$_hook_result"
      else
        echo "HOOK=$_section STATUS=failed COMMAND=$_trimmed EXIT=$_cmd_exit TIMED_OUT=$_timed_out BUDGET=$_section_budget DURATION_MS=$_duration_ms"
      fi

      if [ "$_timed_out" = "true" ]; then
        echo "Stride $_section hook command $((_cmd_index + 1))/$_cmd_total timed out after ${_section_budget}s budget: $_trimmed" >&2
      else
        echo "Stride $_section hook failed on command $((_cmd_index + 1))/$_cmd_total: $_trimmed" >&2
      fi
      [ -n "$_cmd_stderr" ] && echo "$_cmd_stderr" >&2
      rm -f "$_completed_file" "$_remaining_file" "$_output_file"
      return 2
    fi

    rm -f "$_cmd_stdout_file" "$_cmd_stderr_file"
    _cmd_index=$((_cmd_index + 1))
  done

  # (D255) The loop ran to completion: close the delta. The failure path above
  # returns 2 before reaching here, so a vetoed completion records nothing and
  # the retry starts a fresh window (its pre-retry commits then fall back to
  # the window model — over-report, never loss). An unresolvable HEAD (no
  # commits yet) also records nothing.
  if [ "${HOOK_NAME:-}" = "after_doing" ] && [ -n "${SNAP_OWNED_H0:-}" ]; then
    SNAP_OWNED_H1=$(git rev-parse HEAD 2>/dev/null || printf '')
    [ -n "${SNAP_OWNED_H1:-}" ] && SNAP_OWNED_LOOP_RAN=true
  fi

  # Per-file diff snapshot (G148/W719) — no-op outside after_doing (gates on
  # the GLOBAL $HOOK_NAME). Calling run_stride_section for "after_goal" does
  # NOT re-trigger this: $HOOK_NAME is "after_goal" during that call (W1453),
  # which never equals "after_doing".
  # (W1093) This is the REFRESH of the early pre-loop snapshot — keep it: the
  # gate's commands may modify files, and this re-captures the final tree.
  finalize_after_doing

  _end_secs=$(date +%s)
  _duration=$((_end_secs - _start_secs))
  # (W1455) duration_ms is the hook-execution.md contract field. Guard against
  # clock weirdness — never emit a negative duration.
  _duration_ms=$(( $(now_ms) - _start_ms ))
  [ "$_duration_ms" -lt 0 ] && _duration_ms=0
  # (W3280) Every command passed: the finished outcome.
  stride_hook_outcome_end "$_section" "$_duration_ms" < /dev/null > /dev/null 2>&1 || :

  if [ "$HAS_JQ" = "true" ]; then
    _completed_json=$(jq -R . < "$_completed_file" | jq -s . 2>/dev/null || echo "[]")
    _output_json=$(jq -s . < "$_output_file" 2>/dev/null || echo "[]")

    # duration_seconds is DEPRECATED in favor of duration_ms (the
    # hook-execution.md field name) — kept for one release for any
    # consumer still parsing it.
    _hook_result=$(jq -n \
      --arg hook "$_section" \
      --argjson duration "$_duration" \
      --argjson duration_ms "$_duration_ms" \
      --argjson completed "$_completed_json" \
      --argjson outputs "$_output_json" \
      '{
        hook: $hook,
        status: "success",
        commands_completed: $completed,
        commands_output: $outputs,
        duration_ms: $duration_ms,
        duration_seconds: $duration
      }')
    # (D234) Persist BEFORE printing: stdout on the exit-0 path reaches the
    # transcript, not the model, so the file is the only channel the agent can
    # actually read this figure back from.
    write_hook_result "$_section" "$_hook_result"
    printf '%s\n' "$_hook_result"
  fi

  rm -f "$_completed_file" "$_output_file"
  return 0
}

# --- Canonical response-file fast path (D118) ---
# The harness can truncate a large /complete tool_response.stdout mid-JSON,
# which silently breaks after_goal detection and env extraction. When the agent
# (or a PreToolUse capture) has written the full API response to the canonical
# file ($RESPONSE_FILE), prefer it over the truncatable stdout. Prints the
# file's JSON when it is present AND parses as valid JSON; prints nothing
# otherwise so the caller falls back to the tool_response.stdout parse. Gated on
# $HAS_JQ — the validity check needs jq, and a garbage/truncated file must never
# shadow the stdout fallback. Best-effort only: a stale-but-valid file is used
# as-is (D119's fresh call is the reliability guarantee, not this fast path).
read_canonical_response() {
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "${RESPONSE_FILE:-}" ] || return 0
  [ -f "$RESPONSE_FILE" ] || return 0

  local _content
  _content=$(cat "$RESPONSE_FILE" 2>/dev/null) || return 0
  [ -n "$_content" ] || return 0

  # Validate before trusting it — a truncated/garbage file must fall through.
  echo "$_content" | jq -e . > /dev/null 2>&1 || return 0

  printf '%s' "$_content"
}

# (W1609) Capture the current API response to the canonical file. The hook is a
# PostToolUse observer, so the freshest untruncated data it can persist is THIS
# call's tool_response.stdout when it parses as complete JSON. Writing it keeps
# $RESPONSE_FILE current for the file-first resolver below: the claim env-cache
# refresh and after_goal detection then read the CURRENT call's data instead of
# a stale prior-call file. When the current stdout is itself truncated the file
# is left untouched, so a value written out-of-band (a `curl ... | tee
# "$RESPONSE_FILE"` / `--output` passthrough on the completion/claim/
# mark_reviewed curls, or a future PreToolUse capture) survives as the
# best-effort source. Only complete, valid JSON is ever written — a truncated
# blob must never overwrite a good file. Gated on $HAS_JQ.
# (W1609) Unwrap the API payload string from a hook input's .tool_response: the
# Claude Code Bash tool wraps it as {"stdout":"<json>"}, other harnesses carry
# the API JSON directly. Prints the unwrapped payload (possibly truncated), or
# nothing. Single-sourced so the read side (extract_response_payload) and the
# write side (capture_canonical_response) share one unwrap and cannot diverge.
unwrap_tool_response() {
  local _hook_input="$1"
  local _response _payload

  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "$_hook_input" ] || return 0

  _response=$(echo "$_hook_input" | jq -r '.tool_response // ""' 2>/dev/null || echo "")
  [ -n "$_response" ] || return 0

  if echo "$_response" | jq -e 'type == "object" and has("stdout")' > /dev/null 2>&1; then
    _payload=$(echo "$_response" | jq -r '.stdout // ""' 2>/dev/null)
  else
    _payload="$_response"
  fi

  printf '%s' "$_payload"
}

capture_canonical_response() {
  local _hook_input="$1"
  local _payload

  [ "${HAS_JQ:-false}" = "true" ] || return 0
  [ -n "${RESPONSE_FILE:-}" ] || return 0

  _payload=$(unwrap_tool_response "$_hook_input")
  [ -n "$_payload" ] || return 0
  # Only persist a COMPLETE, valid API JSON — a truncated blob must never
  # overwrite a good (e.g. curl-tee'd) canonical file.
  echo "$_payload" | jq -e . > /dev/null 2>&1 || return 0

  printf '%s' "$_payload" | stride_state_write "$RESPONSE_FILE" || true
}

# --- (D511) The claim reply inside a claim command's mixed output ---
# A claim command can print more than the reply: a directory listing before the
# curl, an `echo` after it, a `-w` status code. The claim branch reads this
# call's output as ONE JSON document, so any other text used to lose the claim
# id, the task file and the attachments without a word. These helpers find the
# reply in that output before anything reads it. They read only what THIS call
# printed (or the file the harness itself moved that output to), never the
# canonical response file, which survives across calls (D226).

# One line, fixed text: it never quotes the reply, the token or the URL. Kept
# byte-identical to $script:StrideClaimWarning in stride-hook.ps1.
STRIDE_CLAIM_WARNING="Stride: the hook could not save a claim id from this claim command. If the claim succeeded, it gets no heartbeats and no step events, so it can expire during the work, and its .stride/.task-<IDENTIFIER>.json may be missing. To repair it, check that TASK_ID in .stride-env-cache is this task's id, then append TASK_CLAIM_ID='<claim_id>' there with the claim_id from this claim's own reply, only if it is a whole number (digits only). Next time, let the claim command print nothing but the reply."

# Prints every top-level JSON object in the text on stdin, raw, one per line,
# and a line `!cut` when an object is broken or never closes. The text is read
# as records separated by `"`, so string contents are skipped whole and only the
# short runs between strings are walked: linear in the size of the output.
#
# The output is untrusted, and a task's own text can hold JSON shaped like a
# claim reply, so an object INSIDE a broken or cut-off one must never be taken
# for a top-level one. In JSON a nested object always follows `:`, `,` or `[`,
# with nothing but JSON punctuation back to the last string, and is always
# followed by `,`, `]` or `}`. An object with either mark is refused, wherever
# the output starts, so a reply that lost its beginning gives nothing. After one
# refusal only an object at the start of a line counts.
#
# A newline between tokens becomes a space, which JSON treats the same; every
# number and string keeps its own bytes. jq judges the result, not this scan.
claim_json_objects() {
  LC_ALL=C awk '
    BEGIN { RS = "\""; FS = "\001" }
    { P[NR] = $0 }
    # Whether the string part k ends in an escaped quote.
    function escaped(k,   n, t) {
      t = P[k]; n = length(t)
      while (n > 0 && substr(t, n, 1) == "\\") n--
      return (length(t) - n) % 2
    }
    # Walks the object whose first key opens after part i. Returns the part it
    # closes in (and the offset in ENDPOS), 0 when it is not JSON, -1 when the
    # text ends first. k, a global, is left at the last part it read.
    function walk(i,   d, j, n, c, t) {
      d = 1; k = i
      while (1) {
        # A string: parts k+1 on, up to the first quote that is not escaped.
        for (k++; k < N; k++) {
          if (index(P[k], "\n")) return 0
          if (!escaped(k)) break
        }
        if (k >= N) return -1
        k++
        t = P[k]
        if (t !~ /^[ \t\r\n]*[]:,}]/) return (k == N && t ~ /^[ \t\r\n]*$/) ? -1 : 0
        n = length(t)
        for (j = 1; j <= n; j++) {
          c = substr(t, j, 1)
          if (c == "{" || c == "[") d++
          else if (c == "}" || c == "]") { if (--d == 0) { ENDPOS = j; return k } }
          else if (c !~ /[-+0-9.eEtrufalsn:, \t\r\n]/) return 0
        }
        if (k >= N) return -1
        if (t !~ /[{,:[][ \t\r\n]*$/) return 0
      }
    }
    function flat(t) { gsub(/[\r\n]/, " ", t); return t }
    END {
      N = NR; i = 1; strict = 0
      while (i < N) {
        if (match(P[i], /[{][ \t\r\n]*$/)) {
          pre = substr(P[i], 1, RSTART - 1); from = RSTART
          line_start = (pre == "") ? (i == 1) : (substr(pre, length(pre), 1) == "\n")
          nested = (pre ~ /(:|,|\[)[ \t\r\n]*$/ && pre ~ /^[][{},:+0-9.eEtrufalsn \t\r\n-]*$/)
          if (nested) { strict = 1; print "!cut" }
          else if (line_start || !strict) {
            r = walk(i)
            if (r > 0 && substr(P[r], ENDPOS + 1) ~ /^[ \t\r\n]*[]},:]/) {
              strict = 1; print "!cut"
              P[r] = substr(P[r], ENDPOS + 1); i = r
              continue
            }
            if (r > 0) {
              printf "%s", flat(substr(P[i], from))
              for (j = i + 1; j < r; j++) printf "\"%s", flat(P[j])
              printf "\"%s\n", flat(substr(P[r], 1, ENDPOS))
              P[r] = substr(P[r], ENDPOS + 1); i = r
              continue
            }
            strict = 1
            print "!cut"
            # A failed walk may read far, so stop once such walks have read
            # the text 20 times over: it holds no reply worth the time.
            spent += k - i
            if (spent > 20 * N) exit
          }
        }
        i++
      }
    }
  ' 2>/dev/null
}

# Reads a claim command's whole output on stdin. The first line of the result
# is one word, and the raw JSON follows for the first three:
#   reply       a claim reply that carries a claim_id
#   reply-old   a claim reply with none (an older server)
#   refused     the server's error body: nothing was claimed
#   unreadable  no reply, a cut-off one, or two that differ
# A leading `clean ` says the output was that one document and nothing else.
classify_claim_output() {
  local _text _kind
  _text=$(cat)
  # An error member that is null, false or empty reports no error. A bare task
  # (`jq .data`) lost its claim id on the way here; an older server never sent
  # one, but does wrap the task in `data`.
  _kind=$(printf '%s' "$_text" | jq -rs '
    def failed: [.error, .errors] | any(. != null and . != false and . != "" and . != [] and . != {});
    if length != 1 then "mixed"
    else .[0]
      | if type != "object" then "unreadable"
        elif ((.data? | objects | .id) // .id) != null and .claim_id != null then "reply"
        elif ((.data? | objects | .id) // null) != null then "reply-old"
        elif .id == null and .claim_id == null and failed then "refused"
        else "unreadable" end
    end' 2>/dev/null) || _kind="mixed"
  if [ "$_kind" != "mixed" ]; then
    printf 'clean %s\n%s' "$_kind" "$_text"
    return 0
  fi
  # Mixed output is judged more strictly than a lone document: only the
  # envelope a claim answers with counts, so a bare task or another endpoint's
  # response printed beside it does not. The same reply printed twice is one
  # reply. An error body after the reply means the reply is not this call's.
  # Refused needs that body to come last: what follows one may be a retry.
  printf '%s' "$_text" | claim_json_objects | jq -Rnr '
    def failed: [.error, .errors] | any(. != null and . != false and . != "" and . != [] and . != {});
    [inputs | . as $raw
      | if $raw == "!cut" then {cut: true}
        else (try fromjson catch {}) | objects
          | if (.data | type) == "object" and (.data.id | type) == "number"
               and ((.claim_id | type) == "number"
                    or ((.hook | type) == "object" and .hook.name == "before_doing"))
            then {raw: $raw, reply: true, key: [.data.id, .claim_id]}
            elif .claim_id == null and failed then {raw: $raw, err: true}
            else {other: true} end
        end] as $all
    | [$all[] | select(.reply)] as $r
    | ([$all[] | select(.reply or .err)] | last // {}) as $last
    | if ($r | length) > 0 and ($r | map(.key) | unique | length) == 1 and ($last.err | not)
      then (if $r[0].key[1] == null then "reply-old" else "reply" end), $r[0].raw
      elif ($r | length) == 0 and ($all | last // {}).err and ([$all[] | select(.cut)] | length) == 0
      then "refused", $last.raw
      else "unreadable" end' 2>/dev/null || printf 'unreadable\n'
}

# Prints the path of the file the harness moved this call's large output to, or
# nothing. Only a notice that OPENS the output is believed: the same words
# further down are something the command printed.
claim_persisted_output_file() {
  local _path
  _path=$(printf '%s\n' "$1" | awk '
    /^[ \t\r]*$/ || /^[ \t]*<persisted-output>[ \t\r]*$/ { next }
    { if ($0 ~ /^[ \t]*(Output too large[^\/]*)?Full output saved to: *"?\//) {
        sub(/^[^\/]*/, ""); sub(/"?[ \t\r]*$/, ""); print }
      exit }' 2>/dev/null)
  [ -n "$_path" ] && [ -f "$_path" ] && printf '%s' "$_path"
  return 0
}

# Replaces this call's output in $INPUT with $1, one JSON document or nothing,
# so every later reader sees that alone. Fails without touching $INPUT. Never
# call it in a pipeline: the subshell would keep the new $INPUT to itself.
set_claim_output() {
  local _new
  _new=$({ printf '%s\n' "$INPUT"; printf '%s' "$1" | jq -Rs .; } | jq -cs \
    'if length == 2 then .[1] as $out | .[0] | .tool_response = {stdout: $out} else error("input") end' 2>/dev/null) || return 1
  [ -n "$_new" ] && INPUT="$_new"
}

# Sets CLAIM_OUTPUT_KIND to one of classify_claim_output's words and, when the
# reply was surrounded by other text, leaves $INPUT holding the reply alone.
# The identity gate below is untouched: it still decides whether the reply's
# task is the one being recorded.
CLAIM_OUTPUT_KIND=""
normalize_claim_output() {
  local _text _file _found _kind _raw _known
  CLAIM_OUTPUT_KIND="unreadable"
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  _text=$(unwrap_tool_response "$INPUT")
  [ -n "$_text" ] || return 0
  _file=$(claim_persisted_output_file "$_text")
  [ -z "$_file" ] || _text=$(cat "$_file" 2>/dev/null) || return 0
  _found=$(printf '%s' "$_text" | classify_claim_output)
  _kind=${_found%%$'\n'*}
  _raw=${_found#*$'\n'}
  case "$_kind" in
    reply | "clean reply")
      # A new claim always has a new id. The id the cache already holds means
      # the command printed an earlier claim's reply and none of its own.
      _known=$(stride_heartbeat_read_cache | sed -n 2p)
      if [ -n "$_known" ] && [ "$(printf '%s' "$_raw" | jq -r .claim_id 2>/dev/null)" = "$_known" ]; then
        _kind="unreadable"
      fi ;;
  esac
  case "$_kind" in
    "clean "*)
      CLAIM_OUTPUT_KIND=${_kind#clean }
      # The whole output is one document already; only a persisted one moves.
      [ -z "$_file" ] || set_claim_output "$_raw" || :
      return 0 ;;
  esac
  case "$_kind" in
    reply | reply-old | refused) ;;
    *) _kind="unreadable"; _raw="" ;;
  esac
  # Several documents in one output read as one stream further down, which put
  # two task ids in one cache value: with no reply to keep, nothing is kept and
  # the canonical response file supplies the identity, as for a cut-off reply.
  set_claim_output "$_raw" || _kind="unreadable"
  CLAIM_OUTPUT_KIND="$_kind"
}

# Whether this claim ends without its id in the env cache. An older server's
# reply has none to save and a refused claim has nothing to report on.
claim_id_was_lost() { # $1 = the claim id read from the reply, or empty
  case "$CLAIM_OUTPUT_KIND" in reply-old | refused) return 1 ;; esac
  [ -n "$1" ] && [ "$(stride_heartbeat_read_cache | sed -n 2p)" = "$1" ] && return 1
  return 0
}

# Prints the section's JSON with the warning added at the root, or the warning
# alone when no section printed. Spliced as text so it also works without jq.
add_claim_warning_json() { # $1 = the section's JSON, or empty
  local _head
  _head='{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"'"$STRIDE_CLAIM_WARNING"'"},"systemMessage":"'"$STRIDE_CLAIM_WARNING"'"'
  case "$1" in
    "{"*) printf '%s,%s' "$_head" "${1#\{}" ;;
    *) printf '%s}' "$_head" ;;
  esac
}

# --- After-goal detection (W504) ---
# Inspects the response payload for an `after_goal` entry in the response's
# `hooks` array. The server bundles after_goal alongside before_review (post +
# /complete) or after_review (post + /mark_reviewed) when the completing task is
# the last child of a parent goal. Returns 0 when after_goal is present in the
# payload, 1 otherwise. Gated on $HAS_JQ — environments without jq cannot parse
# the response and degrade cleanly to "no after_goal detected".
#
# (D118/W1609) Payload source order is owned by the single shared resolver
# extract_response_payload: canonical response file first (survives harness
# truncation), then the tool_response.stdout unwrap, then the W1086 persisted-
# output file. Delegating here keeps after_goal detection, env forwarding, and
# the claim env-cache refresh on ONE resolver so they can never diverge.
# Pure jq predicate on an ALREADY-resolved payload string (no $INPUT unwrap):
# does it carry an after_goal hook entry? Single-sourced so response_has_after_goal
# and route_after_goal share one after_goal detection expression (D119).
payload_has_after_goal() {
  local _payload="$1"
  [ "${HAS_JQ:-false}" = "true" ] || return 1
  [ -n "$_payload" ] || return 1
  echo "$_payload" \
    | jq -e '(.hooks // []) | map(select(.name == "after_goal")) | length > 0' \
        > /dev/null 2>&1
}

response_has_after_goal() {
  local _hook_input="$1"

  [ "$HAS_JQ" = "true" ] || return 1

  payload_has_after_goal "$(extract_response_payload "$_hook_input")"
}

# --- Server-supplied hook env forwarding (W1453) ---
# hook-execution.md declares the server's hook env block the single source of
# truth for the variables the executor exports. The helpers below extract the
# `env` object from the hook entry of an intercepted response (singular
# `.hook` on claim responses, `.hooks[]` on /complete and /mark_reviewed),
# escape each value, export it into the running shell (set -a), and write it
# to the env cache (D260: replacing any prior record for the keys this call
# writes, not appending) so follow-up agent commands (e.g. the after_goal
# PATCH) can still read the values. Keys the server omits export as empty strings.

# Single-quote a value for a file sourced by the shell. Embedded single
# quotes become '\'' — nothing inside single quotes is ever interpreted, so
# a crafted task title cannot inject commands into the executor.
sq_escape() {
  # _q is the 4-char sequence '\'' (close quote, escaped quote, reopen quote).
  local _q="'\\''"
  local _v="${1//\'/$_q}"
  printf "'%s'" "$_v"
}

# Peel the API payload out of Claude Code hook input: .tool_response may wrap
# the API JSON as {"stdout":"<json>"} (Bash tool) or carry it directly (other
# harnesses). Prints the payload JSON, or nothing when unparseable/no jq.
#
# (D118/W1609) The single shared response resolver. Source order:
#   1. the canonical response file (survives harness truncation) — D118
#   2. tool_response.stdout, unwrapped from the Claude Code {"stdout":...} shape
#      or taken raw (other harnesses), when it is complete valid JSON
#   3. the W1086 persisted-output file named by a "Full output saved to: <path>"
#      stdout notice, when stdout was too large to inline
# Falls back to the best-effort (possibly truncated) stdout blob as a last
# resort; callers jq-guard their own use, so a truncated blob degrades cleanly.
# Reused by response_has_after_goal, the env-forwarding path, AND the claim
# env-cache/TASK_BASE_REF refresh so none of them can diverge (W1609 pitfall).
extract_response_payload() {
  local _hook_input="$1"
  local _payload _notice _persist_line _persist_path _persist_json

  [ "$HAS_JQ" = "true" ] || return 0

  # (D118) Fast path — prefer the untruncated canonical response file.
  _payload=$(read_canonical_response)
  if [ -n "$_payload" ]; then
    printf '%s' "$_payload"
    return 0
  fi

  # Unwrap the current call's stdout payload (shared with capture_canonical_response).
  _payload=$(unwrap_tool_response "$_hook_input")
  [ -n "$_payload" ] || return 0

  # Use the stdout payload when it is complete, valid JSON.
  if echo "$_payload" | jq -e . > /dev/null 2>&1; then
    printf '%s' "$_payload"
    return 0
  fi

  # (W1086) Shape 3: persisted-output file fallback. When the response is large,
  # Claude Code writes the tool output to a file and leaves only a notice —
  # "Full output saved to: <absolute path>" — in stdout. Recover the API JSON by
  # reading that file. The path is harness-controlled, so require an existing
  # regular file and parse it with jq only — never source, eval, or write to it.
  # _payload is guaranteed non-empty here (the early return above), and for the
  # non-wrapped harness shape it already holds the raw stdout notice.
  _notice="$_payload"
  if printf '%s' "$_notice" | grep -qi 'saved to'; then
    # Keep the path from its first "/" to end of the notice line so a path
    # containing spaces survives; tolerate the notice wrapping it in quotes.
    _persist_line=$(printf '%s\n' "$_notice" | grep -i 'saved to' | head -1)
    _persist_path="/${_persist_line#*/}"
    _persist_path="${_persist_path%\"}"
    if [ -n "$_persist_line" ] && [ -f "$_persist_path" ]; then
      _persist_json=$(cat "$_persist_path" 2>/dev/null || echo "")
      if [ -n "$_persist_json" ] && echo "$_persist_json" | jq -e . > /dev/null 2>&1; then
        printf '%s' "$_persist_json"
        return 0
      fi
    fi
  fi

  # Best-effort last resort: whatever we unwrapped (possibly truncated).
  printf '%s' "$_payload"
}

# Print escaped KEY='value' assignment lines for the env object of the named
# hook entry in the payload. Keys must be valid shell identifiers — anything
# else is dropped, because an unquoted key left of `=` in a sourced file is
# the real injection vector. HOOK_NAME is excluded: the executor routes on
# its own script-global and a cached HOOK_NAME line would misroute every
# later invocation. TASK_BASE_REF is excluded: it is a client-only diff
# anchor owned by the claim branch (W1086). Values go through jq's @sh so
# embedded quotes and newlines cannot escape the single-quoting.
# (D226) The jq filter below fences the TASK_BASE_REF namespace by PREFIX
# rather than by equality. D142 excluded TASK_BASE_REF as a client-only diff
# anchor; D226 added TASK_BASE_REF_OWNER, _UNPROVEN, _TRUSTED and the per-task
# TASK_BASE_REF_<id> records to the same family, and each one defeats a
# different rule in the base selection. Fencing the namespace declares that the
# client owns it, and covers the next key added without anyone remembering to
# update the filter.
#
# (D273) That protection is per-FAMILY, not automatic — a new family needs its
# own prefix here, and TASK_NARROWED was added without one. The consequence was
# concrete rather than theoretical: apply_env_lines wrote these lines to the
# cache in the same before_review invocation that then runs the self-heal, and
# task_narrowed_for reads the file with `tail -n 1`, so a server-supplied
# TASK_NARROWED_<id> outranked the record the capture wrote and steered the
# retry into narrowing — an outside party forcing the UNDER-report direction
# this whole subsystem exists to prevent. (D260) It APPENDED when this was
# found; it now replaces in place for the keys each call writes, so a future
# unfenced family would fare WORSE than described here — the forwarded line
# would DELETE the capture's record rather than outrank it. Same escalation
# the D258 paragraph below records, for the same reason. TASK_BASE_AT is fenced on the same
# terms: a supplied stamp would let an outside party keep a dead window alive
# (or retire a live one) and reach the same narrowing decision one step
# earlier. Every client-owned family belongs in this list.
#
# (D258) TASK_HEAD_REF was the last family still outside this list, and it was
# the one with the sharpest consequence. D226's reasoning — that server data
# must not set record-namespace keys — applies to head refs at least as hard:
# they define where a task's window CLOSES, so they drive the D236/D244
# commit-attribution walk directly. And an injected one is durable in a way an
# injected base ref is not: record_task_head_ref only ever repairs the
# COMPLETING task's own id, so a record forged for any OTHER id is never
# repaired, and select_kept_window_records emits every surviving head line
# without per-key dedup. When this was found, apply_env_lines appended, so the
# forged line sat BESIDE the genuine one and won on a last-match read.
# (D260) It now replaces in place for the keys each call writes, which makes
# the consequence WORSE rather than better for any family that ever escapes
# this filter: a forged key would DELETE the genuine record instead of merely
# outranking it. Not reachable today — all five families plus STRIDE_ are
# fenced below — but whoever adds the sixth family should know the blast
# radius grew.
#
# Not theoretical — demonstrated end to end. A synthetic complete response for
# an OUTER task whose hooks[].env carried TASK_HEAD_REF_<nested_id> pointing at
# the root commit planted a forged window head, and the outer's uploaded
# snapshot then gained the nested task's file relative to an uninjected
# control. TASK_OWNED_* and TASK_BASE_REF_* controls in the same env were
# correctly dropped, which is exactly what made the asymmetry visible.
#
# With this clause every client-owned record family is fenced: the five
# task_*_key families plus STRIDE_. What remains is the structural gap the
# note above describes — a deny-list cannot cover a key nobody has thought of,
# and PATH/BASH_ENV/IFS/GIT_SSH_COMMAND still pass — which is filed as D275
# and deliberately out of scope here.
#
# (D273) STRIDE_ is fenced for the same reason one level up. The executor's own
# tuning knobs are client-owned by definition — none is meant to arrive from the
# server — and STRIDE_OPEN_WINDOW_MAX_AGE_SECS in particular decides the age
# horizon, so a supplied value of 9999999999 would make every abandoned window
# read live again and restore the exact D271 under-report this task retires.
# Fencing the prefix rather than the one name covers the next knob added.
#
# NOTE (out of scope here, filed separately): this filter is a DENY-list, so
# every key it does not name still reaches apply_env_lines' eval and the env
# cache — including PATH, BASH_ENV, IFS and GIT_SSH_COMMAND. That is a
# pre-existing hole, not one this task opened, and closing it properly means
# turning this into an ALLOW-list of the documented hook-env keys.
#
# The match is case-SENSITIVE here and case-INsensitive in the ps1 twin, and
# that difference is deliberate: each matches the variable semantics of its own
# platform. Bash variables are case-sensitive, so Task_Base_Ref_100 lands in a
# different variable and cannot collide with the names the guard reads; Windows
# environment variables are case-insensitive, so that same key WOULD be found
# there. Do not harmonize the two — making the ps1 side case-sensitive re-opens
# the hole it closes.
#
# NOTE for editors: the filter is a single-quoted shell string, so it cannot
# contain an apostrophe. Comments belong here, not inside it.
# (D275) The key filter is an ALLOW-list of the exact names the executor
# documents, and it has to be: everything that gets past here is eval'd under
# `set -a` by apply_env_lines AND appended to .stride-env-cache, which
# load_env_cache exports on every later invocation. So a key that slips
# through is not a one-off — it is durable until the next claim truncates the
# cache, and it arrives from an API response body.
#
# The previous filter was a DENY-list naming HOOK_NAME and five client-owned
# families, which is wrong by construction here because the dangerous set is
# open-ended: PATH, BASH_ENV, IFS, ENV, SHELLOPTS, LD_PRELOAD, DYLD_*,
# GIT_SSH_COMMAND, GIT_EXTERNAL_DIFF, GIT_CONFIG* and PS4 all passed it. A
# server-supplied PATH re-points every later git, curl, date, jq and grep the
# hook runs, in the SAME process, which is code execution on the developer
# machine sourced from a response body.
#
# EXACT names, not prefixes. The server is the untrusted party, so `TASK_*`
# would readmit exactly the client-owned families the old filter had to name
# one by one; enumerating instead means those are excluded because they are
# not on the list, rather than because someone remembered to exclude them.
# HOOK_NAME is documented but deliberately absent: the executor routes on its
# own value and sets it around the section run, and hook-execution.md records
# that it is never taken from the server or written to the cache.
#
# The list is the Variable Inventory in skills/stride-workflow/hook-execution.md.
# Adding a documented variable there means adding it here, and the suite has a
# case that fails if the two drift.
STRIDE_HOOK_ENV_ALLOW='["TASK_ID","TASK_IDENTIFIER","TASK_TITLE","TASK_DESCRIPTION","TASK_STATUS","TASK_COMPLEXITY","TASK_PRIORITY","TASK_NEEDS_REVIEW","BOARD_ID","BOARD_NAME","COLUMN_ID","COLUMN_NAME","AGENT_NAME","GOAL_ID","GOAL_IDENTIFIER","GOAL_TITLE","GOAL_DESCRIPTION"]'

extract_hook_env() {
  local _payload="$1" _name="$2"
  [ "$HAS_JQ" = "true" ] || return 0
  [ -n "$_payload" ] || return 0
  printf '%s' "$_payload" | jq -r --arg name "$_name" --argjson allow "$STRIDE_HOOK_ENV_ALLOW" '
    (
      (.hooks // []) + (if (has("hook") and (.hook | type == "object")) then [.hook] else [] end)
      | map(select(type == "object" and .name == $name))
      | (first // {})
      | (.env // {})
    )
    | if type == "object" then . else {} end
    | to_entries[]
    | select(.key | test("^[A-Za-z_][A-Za-z0-9_]*$"))
    | select(.key | IN($allow[]))
    | .key + "=" + (.value | tostring | @sh)
  ' 2>/dev/null || true
}

# Export assignment lines into the running shell and write them to the env
# cache (best-effort) so the values survive for follow-up agent commands.
# Every line is KEY='escaped-value' (see extract_hook_env / sq_escape), so
# the eval is confined to plain assignments. Never echoes values to
# stdout/stderr (they may contain task descriptions or other sensitive
# content).
#
# (D260) This used to APPEND unconditionally, and the comment defending that
# gave two reasons which no longer hold:
#
#   "a line-based rewrite would corrupt values with embedded newlines" — true
#   of a LINE-based rewrite, which is why the collapse below is quote-aware
#   instead (the same scanner D257 and D259 use). That objection was correct
#   and is now answered rather than ignored.
#
#   "the next claim truncates the cache anyway, bounding growth" — too coarse.
#   The claim truncates, then this function appends in the SAME invocation, so
#   a single parseable claim ends with two lines per identity key: the rewrite
#   wrote the data block's values, this wrote the env block's. Measured: with
#   data status=doing/title="Task title in data" and hook.env
#   TASK_STATUS=ready/TASK_TITLE="…(stale)", grep -m1 returns the data values
#   and sourcing returns the env values, in ONE run. And within a claim window
#   nothing truncates at all, so every later post hook appends another copy —
#   measured going 2 → 3 → 4 lines for TASK_TITLE across two before_review
#   invocations. Growth is bounded only across claims, not within a window.
#
# WHICH WRITER WINS: the forwarded env block, and that is a deliberate choice
# rather than a consequence. The eval above runs after the cache load, so the
# env value is already what the ## before_doing section receives in its
# process env — verified by running a skewed claim and reading the section's
# own stdout. Making the cache agree therefore changes no behaviour any
# section can observe; the alternative the defect proposed, skipping the
# forward for keys the rewrite already wrote, would have flipped the value the
# section sees, which its own pitfall forbids. So: last write wins, exactly as
# sourcing already resolved it, now with one line to read instead of two that
# disagree.
#
# Scope is the keys THIS call writes. Every other line in the cache is passed
# through untouched, including all five per-task record families — collapsing
# those would reopen D226/D268/D273.
apply_env_lines() {
  local _lines="$1" _keys _rewritten
  [ -n "$_lines" ] || return 0
  set -a
  eval "$_lines" 2>/dev/null || true
  set +a

  # The keys this call is writing — read only from record-START lines, so a
  # continuation line inside a multi-line value can never be mistaken for a key.
  # Emitted SPACE-separated, not newline-separated, because awk's -v cannot
  # carry an embedded newline: with one key a newline-joined list happens to
  # work and with two it silently breaks, so the collapse would have been a
  # no-op on exactly the multi-key case it exists for. Key names are
  # [A-Za-z0-9_] (extract_hook_env's own test enforces it), so a space is an
  # unambiguous delimiter.
  _keys=$(printf '%s\n' "$_lines" | awk -v q="'" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0 }
    { if (!inq && index($0, "=") > 1) printf "%s ", substr($0, 1, index($0, "=") - 1); scan($0) }
  ' 2>/dev/null || true)

  # Drop this call's keys from the cache, then re-append — one record per key,
  # carrying the value just exported. Fails closed: if the scan cannot parse
  # the cache (unbalanced quoting, or no awk) it falls back to the historical
  # append, which duplicates rather than risking a dropped record.
  if [ -n "$_keys" ] && [ -f "$ENV_CACHE" ] && _rewritten=$(awk -v q="'" -v keys="$_keys" '
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; drop = 0; n = split(keys, k, " "); for (i = 1; i <= n; i++) if (k[i] != "") kill[k[i]] = 1 }
    {
      if (!inq) { drop = (index($0, "=") > 1 && (substr($0, 1, index($0, "=") - 1) in kill)) }
      scan($0)
      if (!drop) print
    }
    END { if (inq) exit 1 }
  ' "$ENV_CACHE" 2>/dev/null); then
    {
      [ -n "$_rewritten" ] && printf '%s\n' "$_rewritten"
      printf '%s\n' "$_lines"
    } | write_env_cache || true
  else
    printf '%s\n' "$_lines" | stride_state_append "$ENV_CACHE" || true
  fi
}

# after_goal env: export what the server supplied, default every documented
# GOAL_* key it omitted to an empty string (defined-but-empty, never an
# error), and fall back to the completed task's parent_id from the same
# response payload when GOAL_ID itself is missing or empty. The fallback is
# response-local — the executor still never queries the API for goal state.
export_after_goal_env() {
  local _payload="$1"
  local _lines _supplied _key _parent _collapsed
  _lines=$(extract_hook_env "$_payload" "after_goal")

  # Which keys did the server actually supply? Asked of jq directly (one key
  # name per line) rather than grepped out of the assignment text — a value
  # with an embedded newline could otherwise masquerade as a KEY= line and
  # suppress an omitted key's empty-string default.
  _supplied=""
  if [ "$HAS_JQ" = "true" ] && [ -n "$_payload" ]; then
    _supplied=$(printf '%s' "$_payload" | jq -r '
      (
        (.hooks // []) + (if (has("hook") and (.hook | type == "object")) then [.hook] else [] end)
        | map(select(type == "object" and .name == "after_goal"))
        | (first // {})
        | (.env // {})
      )
      | if type == "object" then . else {} end
      | keys[]
    ' 2>/dev/null || true)
  fi

  for _key in GOAL_ID GOAL_IDENTIFIER GOAL_TITLE GOAL_DESCRIPTION; do
    if ! printf '%s\n' "$_supplied" | grep -qx "$_key"; then
      _lines="${_lines}
${_key}=''"
    fi
  done

  apply_env_lines "$_lines"

  # Parent-id fallback: the server built the after_goal env from the completed
  # child task and omitted GOAL_ID (or sent it empty). The parent id in the
  # same response's data object IS the goal id.
  if [ -z "${GOAL_ID:-}" ] && [ "$HAS_JQ" = "true" ] && [ -n "$_payload" ]; then
    _parent=$(printf '%s' "$_payload" | jq -r '.data.parent_id // .parent_id // empty' 2>/dev/null || true)
    if [ -n "$_parent" ] && [ "$_parent" != "null" ]; then
      GOAL_ID="$_parent"
      export GOAL_ID
    fi
  fi

  # (D245/D257) Collapse the four GOAL_* keys to exactly one cache line each.
  #
  # (D245) established the invariant: a first-match reader (grep -m1) and a
  # sourcing reader of this file must agree. It fixed the one geometry it had
  # in hand by replacing GOAL_ID in place -- but only inside the parent-id
  # fallback above, so the guard ran only when that fallback fired.
  #
  # (D257) Two geometries stayed one response-shape away from that fix, and
  # apply_env_lines was why: it APPENDED every line, supplied or defaulted, on
  # every call. (D260 has since made it replace-in-place for the keys each call
  # writes, so that append no longer happens — the history is kept because it
  # is what these two geometries were.) So within a single claim window, where
  # no claim intervenes to truncate the cache:
  #   1. Run 1 establishes GOAL_ID='7'. Run 2 omits both the GOAL_ID env key
  #      and data.parent_id, so the defaults loop above appended GOAL_ID=''
  #      AFTER the real value and the fallback never ran to clean it up.
  #      grep -m1 then reads the PREVIOUS goal's id while sourcing reads ''.
  #   2. GOAL_IDENTIFIER, GOAL_TITLE and GOAL_DESCRIPTION never had a
  #      replace-in-place at all, so two runs accumulate contradictory pairs
  #      and a first-match reader reconstructs GOAL_ID='7' beside
  #      GOAL_IDENTIFIER='G6' -- two different goals stitched into one
  #      identity. A commit message, PR body or notification built from those
  #      fields then names the wrong goal, which is the harm that matters.
  #
  # Doing it here, unconditionally and for all four keys, is what makes the
  # invariant hold by construction rather than per-geometry: this runs on
  # EVERY after_goal export, whether or not the fallback fired, and it is
  # placed after the fallback so it captures GOAL_ID's final value.
  #
  # The values come from the exported environment, which apply_env_lines has
  # already eval'd -- so the line written is exactly what a sourcing reader
  # would have resolved to, and LAST-WINS SOURCING SEMANTICS ARE PRESERVED
  # rather than changed. An omitted key resolves to the defaults loop's empty
  # string, which is deliberate and contract-mandated (hook-execution.md: a
  # key the server omits is exported defined-but-empty, never absent, so a
  # `set -u` section can reference it) -- and it is also what stops a previous
  # run's value from surviving into a run for a different goal.
  #
  # Scope is exactly these four keys: BOARD_*, COLUMN_* and AGENT_NAME ride the
  # same after_goal env and are deliberately untouched HERE.
  #
  # (D260) This block is NOT redundant with apply_env_lines' own collapse, and
  # the reason is the parent-id fallback above — but state the mechanism
  # exactly, because the obvious one is wrong. apply_env_lines has ALREADY
  # written all four keys by this point (the defaults loop hands it every
  # omitted one as ''), and the fallback then assigns only the SHELL variable.
  # So nothing appends a second GOAL_ID; what would happen without this block
  # is quieter and worse to debug: the cache would keep the empty default while
  # the process env holds the parent id, so the section and the cache would
  # disagree about the goal. Re-emitting all four from the exported values is
  # what closes that gap.
  #
  # The ps1 twin's equivalent block IS fully redundant, because there the
  # fallback writes into the env map BEFORE that port's collapse runs. Two
  # structurally similar blocks, two different answers — check each against its
  # own call order rather than against the other.
  #
  # THE FILTER IS QUOTE-AWARE, AND IT HAS TO BE. A plain `grep -v '^KEY='` is
  # what D245 used, and it was safe there only because GOAL_ID is always a
  # numeric id. GOAL_TITLE and GOAL_DESCRIPTION are free-form and routinely
  # span lines, so a line-based filter deletes the middle of a value instead of
  # a record — the corruption apply_env_lines' comment used to cite as its
  # reason for appending rather than rewriting (D260 answered that objection by
  # making its own collapse quote-aware rather than by ignoring it). Test 10l
  # pins the adversarial shape deliberately: a GOAL_TITLE whose value
  # contains a line reading
  # `GOAL_IDENTIFIER=sneaky`. Extending D245's idiom to all four keys as
  # literally specified would have silently truncated that value.
  #
  # So records are found by shell-quoting state, not by line shape. Every value
  # is sq_escape output — wrapped in single quotes, with embedded quotes as the
  # 4-char sequence '\'' — so scanning for quote state identifies where a
  # record really ends. A line is the START of a record only when the scanner
  # is outside quotes; a continuation line inherits its record's keep/drop
  # decision, whatever it happens to look like. That protects non-GOAL
  # multi-line records (TASK_DESCRIPTION) from a continuation that looks like a
  # GOAL_ key, in the same motion.
  #
  # The scanner's correctness rests on an invariant that is now LOAD-BEARING:
  # every line in the cache is sq_escape (or jq @sh) output, so quoting is
  # balanced. That holds across every current writer, but a future writer
  # emitting an unbalanced line would desynchronise the scanner — and the
  # consequence is not merely a bad diff, because this cache is later sourced
  # with `set -a`, so an orphaned fragment left as a standalone line becomes
  # executable text. So the scanner FAILS CLOSED: if it reaches EOF still
  # inside a quoted value, the input was not what this function is allowed to
  # assume, and it exits non-zero rather than emitting a partially-parsed
  # cache. The `if` below then skips the collapse entirely.
  #
  # Skipping is always the safe degrade — for that case and for a missing awk
  # alike. (D260) What the degraded path actually leaves is not duplicates:
  # apply_env_lines has already collapsed the four keys, so the cache keeps one
  # record each. What goes unrecorded is the fallback's GOAL_ID, leaving the
  # empty default on file while the process env holds the parent id — the same
  # cache/env divergence this block exists to close, never a corrupted or
  # truncated cache.
  if _collapsed=$(awk -v q="'" "$CACHE_KEY_AWK_FNS"'
    function scan(s,   i, c) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (inq) { if (c == q) inq = 0 }
        else if (esc) { esc = 0 }
        else if (c == "\\") { esc = 1 }
        else if (c == q) { inq = 1 }
      }
    }
    BEGIN { inq = 0; esc = 0; drop = 0 }
    {
      # (D288) key_of, not a regex on $0 - same reason as every other cache
      # filter: the awk regex engine aborts on a byte >= 0x80 in a UTF-8
      # locale, and this one sits on a write path too. (No apostrophes in
      # here: this comment lives inside a single-quoted awk program.)
      if (!inq) {
        k = key_of($0)
        drop = (k == "GOAL_ID" || k == "GOAL_IDENTIFIER" \
                || k == "GOAL_TITLE" || k == "GOAL_DESCRIPTION")
      }
      scan($0)
      if (!drop) print
    }
    END { if (inq) exit 1 }
  ' "$ENV_CACHE" 2>/dev/null); then
    {
      [ -n "$_collapsed" ] && printf '%s\n' "$_collapsed"
      for _key in GOAL_ID GOAL_IDENTIFIER GOAL_TITLE GOAL_DESCRIPTION; do
        printf '%s=%s\n' "$_key" "$(sq_escape "${!_key:-}")"
      done
    } | write_env_cache || true
  fi
}

# --- After-goal execution (shared by the D118 fast path and the D119 fresh call) ---
# Export GOAL_* from the given payload and run the local ## after_goal section as
# a blocking hook, restoring HOOK_NAME afterward. Centralised so both detection
# paths run the section identically — and, because route_after_goal invokes
# exactly one path, exactly once (de-dup).
# (D228) An after_goal failure used to be completely silent to the agent.
#
# The swallow itself is deliberate and stays: `run_stride_section` returns 2 on
# a failing command, but a non-zero SCRIPT exit would misreport the completion
# curl, which genuinely succeeded — test 10d pins that. The bug is that exit 0
# also means the stderr diagnostic reaches only the raw transcript, so nothing
# told anyone that `git push origin main` never ran. Meanwhile the server's
# grace-window worker treats ABSENCE of a report as success and flips the goal
# to Done — it has no git access and cannot know a push did not land. So the
# work silently stays local and the board says it shipped.
#
# Three channels, none of which changes the exit code:
#   1. a loud stderr line naming the consequence, in the W1658 idiom.
#   2. a durable marker under .stride/, which is already gitignored AND already
#      excluded from the diff snapshot, which the after_review cleanup block
#      does not delete, and which is CLEARED when a later after_goal succeeds.
#   3. hookSpecificOutput.additionalContext, merged into after_goal's own
#      structured object — BEST-EFFORT ONLY, see the limitation below.
#
# THE LIMITATION, measured rather than assumed. Claude Code parses hook stdout
# as ONE JSON document. When a primary section (## before_review) also ran and
# emitted its own object, stdout carries TWO concatenated documents, a strict
# parse fails with "Extra data", and the field is never read. That is this
# repo's own configuration. So channel 3 lands only when after_goal's object is
# the sole document on stdout, and channels 1 and 2 are what carry the report
# in the common case. An earlier version of this comment claimed the merge kept
# stdout to a single document; that was wrong, and review caught it. Making the
# whole stdout a single document is a wider change to a contract other
# consumers read — filed separately rather than smuggled in here.
after_goal_failure_context() {
  printf 'Stride after_goal FAILED for goal %s. The `## after_goal` section did not complete, so its `git push origin main` did NOT run — the goal work is committed LOCALLY ONLY. The server grace-window worker will still mark the goal Done; that is bookkeeping and pushes nothing. Verify with `git log origin/main..main --oneline` (expect empty) and push, or re-run the after_goal commands.' \
    "${GOAL_IDENTIFIER:-${GOAL_ID:-unknown}}"
}

# Merge the PostToolUse context field into the section's structured JSON so a
# single object carries both. Falls back to the original text unchanged when jq
# is absent or the payload does not parse — never drops the domain output.
augment_after_goal_failure_json() {
  local _json="$1" _ctx _merged
  [ "${HAS_JQ:-false}" = "true" ] || { printf '%s' "$_json"; return 0; }
  [ -n "$_json" ] || { printf '%s' "$_json"; return 0; }
  _ctx=$(after_goal_failure_context)
  # NOT `jq -c`: run_stride_section emits pretty-printed JSON and the existing
  # bash suite matches on the spaced form, so compacting here would change the
  # shape those assertions read. Note the ps1 twin emits the COMPACT form via
  # ConvertTo-Json -Compress and its own suite asserts that — so the contract
  # is evidently whitespace-tolerant across platforms, and any consumer must
  # treat it as such. Keeping the spaced form here is about not churning this
  # side, not about a contract that forbids the other.
  _merged=$(printf '%s' "$_json" | jq \
    --arg ctx "$_ctx" \
    '. + {hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $ctx}}' 2>/dev/null || true)
  if [ -n "$_merged" ]; then
    printf '%s' "$_merged"
  else
    printf '%s' "$_json"
  fi
}

# Loud stderr notice plus a durable marker. Both survive whether or not the
# JSON merge above is honoured by the harness.
report_after_goal_failure() {
  local _dir="$PROJECT_DIR/.stride" _ctx
  _ctx=$(after_goal_failure_context)
  printf 'stride-hook: AFTER_GOAL UNRESOLVED — %s\n' "$_ctx" >&2
  stride_dir_make || return 0
  # Plain key=value, matching .stride-diff-upload-state's existing convention
  # rather than inventing a second one — and it sidesteps hand-rolled JSON
  # escaping for a value that contains both quotes and backticks.
  {
    printf 'unresolved=yes\n'
    printf 'pushed=no\n'
    printf 'goal_id=%s\n' "${GOAL_ID:-}"
    printf 'goal_identifier=%s\n' "${GOAL_IDENTIFIER:-}"
    printf 'detail=%s\n' "$_ctx"
  } | stride_state_write "$_dir/after-goal-unresolved" || true
}

run_after_goal_section() {
  # (D228) Self-gate rather than trust the callers. Both current call sites
  # already gate on jq, but the marker logic below breaks ASYMMETRICALLY if one
  # ever does not: report_after_goal_failure is pure printf/mkdir and needs no
  # jq, while the CLEAR needs jq to produce the object it tests. An ungated
  # caller would therefore write markers that can never be cleared — round 1's
  # permanent `unresolved=yes`, reintroduced by construction. Nine other
  # functions in this script self-gate the same way, including the sibling
  # augment_after_goal_failure_json.
  [ "${HAS_JQ:-false}" = "true" ] || return 0
  local _payload="$1"
  AFTER_GOAL_ROUTED=true
  # (W1453) Export GOAL_* (server-supplied, with the parent-id fallback for
  # GOAL_ID) before the section runs. The section observes HOOK_NAME=after_goal
  # per the documented contract; the routed value is restored afterwards because
  # the cleanup gate and finalize_after_doing key on it.
  export_after_goal_env "$_payload"
  local _routed_hook_name="$HOOK_NAME"
  export HOOK_NAME="after_goal"
  # (D228) Capture the section's stdout so a failure can be augmented into ONE
  # JSON document rather than emitting a second object beside it. stderr is not
  # captured, so the section's own diagnostics still reach the hook output
  # exactly as before. The exit code is still swallowed — deliberately.
  local _ag_out _ag_rc
  _ag_out=$(run_stride_section "after_goal")
  _ag_rc=$?
  if [ "$_ag_rc" -ne 0 ]; then
    _ag_out=$(augment_after_goal_failure_json "$_ag_out")
    report_after_goal_failure
  elif [ -n "$_ag_out" ]; then
    # (D228) Clear the marker only when the section actually RAN and passed.
    #
    # `run_stride_section` returns 0 for two different things: commands ran and
    # passed, and there were NO commands to run (the empty/absent-section early
    # return). Gating the clear on the exit code alone conflated them, so an
    # empty `## after_goal` deleted a real report without any push having
    # happened — and plugin mode ships exactly that empty fence, so a mode swap
    # after a failure erased the evidence. Review caught it; I introduced it.
    #
    # Output presence is the discriminator because the no-commands path returns
    # BEFORE emitting any JSON, while a real success emits its object. That is
    # sound here specifically: `route_after_goal` gates on HAS_JQ, so this
    # function only ever runs with jq available to produce that object. And the
    # failure direction is the safe one — if the object were ever missing after
    # a real success, the marker merely persists (stale), never erases.
    #
    # WHY BASH CANNOT USE THE PS1'S FLAG — the load-bearing constraint, since
    # the jq argument above would otherwise invite exactly the wrong fix.
    # `_ag_out=$(run_stride_section "after_goal")` is a COMMAND SUBSTITUTION,
    # so any global the function sets is discarded with the subshell. A reader
    # who accepts the jq reasoning could reasonably conclude "then set a flag
    # like the ps1 and drop the jq dependence" — and silently break clearing,
    # because the flag never propagates back. The ps1 can use a flag precisely
    # because it writes its JSON to the host stream and needs no subshell.
    # Same semantics, different mechanism, structural rather than a preference.
    stride_dir_ok && rm -f "$PROJECT_DIR/.stride/after-goal-unresolved" 2>/dev/null || true
  fi
  # (D238) Stash rather than print. stdout must carry exactly ONE JSON document
  # per invocation, and this object is the SECOND one whenever a primary section
  # also ran — Claude Code parses stdout strictly, so two concatenated documents
  # made the whole stream unparseable and every harness-facing field in it was
  # silently dropped. emit_hook_stdout below is now the single writer.
  # NOTE the D228 coupling this deliberately does not disturb: the marker clear
  # above still keys on `_ag_out` being non-empty, captured from
  # run_stride_section's own stdout, which still prints exactly as before.
  AFTER_GOAL_JSON="$_ag_out"
  HOOK_NAME="$_routed_hook_name"
  export HOOK_NAME
}

# (D119) Reliability guarantee. Detect after_goal via a fresh, hook-initiated
# GET /api/tasks/:id/after_goal_status (the compact endpoint from W1613). A curl
# the hook spawns is NOT subject to the Bash-tool output truncation that can gut
# the agent-handed /complete response, and it needs zero agent cooperation. Runs
# the ## after_goal section from the endpoint's compact GOAL_* env when
# after_goal_armed is true. Best-effort: a missing prerequisite (jq/curl/TASK_ID/
# URL/token) or an unreachable / non-JSON endpoint degrades to a clean no-op —
# the server's grace-window worker still completes the goal. Never echoes the
# token. Returns 0 when it reached a definitive answer, 1 when it could not run.
detect_after_goal_via_api() {
  [ "${HAS_JQ:-false}" = "true" ] || return 1
  command -v curl > /dev/null 2>&1 || return 1
  [ -n "${TASK_ID:-}" ] || return 1

  local _api_base _token _resp _armed _payload
  _api_base=$(stride_heartbeat_auth_url)
  _token=$(stride_heartbeat_auth_token)
  [ -n "$_api_base" ] && [ -n "$_token" ] || return 1

  _resp=$(printf 'Authorization: Bearer %s\n' "$_token" | curl -q -s --globoff $(stride_no_proxy "$_api_base") --proto '=http,https' \
    --max-time 10 -H @- "$_api_base/api/tasks/$TASK_ID/after_goal_status" 2>/dev/null || printf '')
  [ -n "$_resp" ] || return 1
  echo "$_resp" | jq -e . > /dev/null 2>&1 || return 1

  _armed=$(echo "$_resp" | jq -r '.after_goal_armed // false' 2>/dev/null || printf 'false')
  # Reached the server and got a definitive answer. Not armed → clean success.
  [ "$_armed" = "true" ] || return 0

  # Wrap the endpoint's flat env into the after_goal-hook-entry shape that
  # export_after_goal_env consumes; carry goal_id as data.parent_id so the
  # GOAL_ID parent-id fallback still applies if env omits it.
  _payload=$(echo "$_resp" \
    | jq -c '{hooks: [{name: "after_goal", env: (.env // {})}], data: {parent_id: .goal_id}}' \
        2>/dev/null || printf '')
  [ -n "$_payload" ] || return 1

  run_after_goal_section "$_payload"
  return 0
}

# --- After-goal routing (W504 / D118 / D119) ---
# Decide whether to run the local ## after_goal section after a /complete or
# /mark_reviewed post. Two mutually-exclusive paths, so the section runs at most
# once (de-dup):
#   * Fast path (D118): when the handed response is COMPLETE, valid JSON it
#     answers definitively — armed runs the section, parseable-but-absent means
#     definitively not armed. No extra round-trip either way.
#   * Reliability guarantee (D119): when the handed response is truncated,
#     absent, or unparseable, ask the server directly with a hook-spawned curl.
route_after_goal() {
  local _payload="$1"

  [ "${HAS_JQ:-false}" = "true" ] || return 0

  if [ -n "$_payload" ] && echo "$_payload" | jq -e . > /dev/null 2>&1; then
    payload_has_after_goal "$_payload" && run_after_goal_section "$_payload"
    return 0
  fi

  detect_after_goal_via_api || true
}

# Exit early if no phase argument or no .stride.md. Placed AFTER the
# capture_changed_files, finalize_after_doing, run_stride_section,
# response_has_after_goal, and hook-env forwarding definitions so tests can
# source this script to use the functions in isolation.
if [ -z "$PHASE" ]; then
  return 0 2>/dev/null || exit 0
fi

# When this script is SOURCED rather than executed, stop here. Sourcing exists
# so tests can drive the functions above in isolation, and this guard must come
# BEFORE the stdin read below.
#
# Kept as cheap insurance rather than as the load-bearing fix (W2131). The
# ordering that made it load-bearing was reverted -- see the .stride.md gate
# below -- but the hazard it names is real and costs nothing to keep out.
# `source file` with no arguments
# leaves the CALLER's positional parameters visible to the sourced script, so a
# helper invoked as `d288_probe shape-gate-notice` makes $1 -- and therefore
# $PHASE -- non-empty inside it. The phase check above then does NOT fire, and
# without this guard the read below would consume the stdin the caller had
# staged for one of those functions. That is not hypothetical: it silently broke
# 19 cases across the D281 and D288 groups, which pipe records into
# write_env_cache immediately after sourcing.
#
# Before the read was hoisted, the .stride.md check happened to absorb this case
# for the temp directories those tests use. It no longer sits above the read, so
# the protection is made explicit here rather than left as a side effect.
if [ "${BASH_SOURCE[0]:-$0}" != "$0" ]; then
  return 0 2>/dev/null || :
fi

if [ ! -f "$STRIDE_MD" ]; then
  return 0 2>/dev/null || exit 0
fi

# Read Claude Code hook input from stdin.
#
# W2131 note on ordering: the unsafe-curl guard below deliberately sits AFTER
# this .stride.md gate, not before it. An earlier revision hoisted the read
# above the gate so the guard would also fire in projects with no .stride.md,
# on the reasoning that such a project "still loses its diff silently". That
# reasoning was wrong: every capture path -- stride_route_command, the
# ENV_CACHE read, self_heal_changed_files_upload, finalize_before_doing -- sits
# below this gate, so a project without a .stride.md captures nothing in the
# first place and has no diff to lose. The hoist bought no protection, and it
# widened the guard's blast radius from Stride-configured projects to every
# project on the machine, since hooks.json fires on every Bash call.
INPUT=$(cat)

# Detect jq availability once
HAS_JQ=false
command -v jq > /dev/null 2>&1 && HAS_JQ=true

# Extract the Bash command from hook JSON
# Try jq first, fall back to pure bash for environments without jq
if [ "$HAS_JQ" = "true" ]; then
  COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""' 2>/dev/null || echo "")
else
  # Pure bash JSON extraction: find "command" : "value"
  _tmp="${INPUT#*\"command\"}"
  # If the expansion didn't change, the key wasn't found
  if [ "$_tmp" = "$INPUT" ]; then
    COMMAND=""
  else
    _tmp="${_tmp#*:}"
    _tmp="${_tmp#*\"}"
    COMMAND="${_tmp%%\"*}"
  fi
fi

if [ -z "$COMMAND" ]; then
  exit 0
fi

# (W3261) Leave the session key for the heartbeat path, which never reads it
# from stdin.
write_session_key

# --- W2131: refuse unsafe Stride API curl shapes (PreToolUse) --------------
#
# The four curl invocation rules are stated in stride-claiming-tasks,
# stride-workflow and stride-completing-tasks. They were still broken under
# load, and the failure is SILENT: the hook reads the API response off stdout
# to capture the diff and refresh the env cache, so hiding stdout means the
# diff is never captured and the task shows an empty changed_files with no
# error at all. A written rule that cannot fail loudly needs a gate.
#
# Scope is deliberately narrow: a command must look like a Stride API call
# before any shape is judged, so ordinary shell usage is never touched.
#
# The command text carries a Bearer token. Nothing below inspects, stores or
# emits any part of it -- matching is on URL and flag/pipe shape only, and the
# refusal message is a static string that never interpolates the command.

# Transformers that consume or alter stdout. tee is NOT here: it is the one
# blessed pipe, because it passes stdout through unchanged.
STRIDE_GUARD_TRANSFORMERS="jq head awk grep sed"

# Resolve the effective command word of a pipeline stage: step over an
# `env`/`command` wrapper and any VAR=VALUE assignments, then basename it, so
# `env FOO=1 /usr/bin/jq` and `jq` resolve alike.
stride_guard_cmd_word() {
  _gw_seg="${1#"${1%%[![:space:]]*}"}"
  while : ; do
    _gw_word="${_gw_seg%%[[:space:]]*}"
    case "$_gw_word" in
      env|command)
        _gw_seg="${_gw_seg#"$_gw_word"}"
        _gw_seg="${_gw_seg#"${_gw_seg%%[![:space:]]*}"}"
        ;;
      ?*=*)
        _gw_seg="${_gw_seg#"$_gw_word"}"
        _gw_seg="${_gw_seg#"${_gw_seg%%[![:space:]]*}"}"
        ;;
      *) break ;;
    esac
  done
  printf '%s' "${_gw_word##*/}"
}

# (W2522) The ONE exemption from the -o/--output refusal: a GET of a task
# attachment, /api/tasks/<id>/attachments/<id>, whose -o/--output target is an
# absolute path under this project's .stride/attachments/<dir>/<file>
# (docs/porting-attachments.md, "Curl-guard exemption"). It exists for an
# operator's manual re-fetch only: the claim hook downloads attachments itself,
# and the agent rules forbid an agent from running curl -o at all.
#
# Deliberately narrow, and judged on the WHOLE command rather than a segment,
# so nothing else can ride along with it:
#   * one simple command and nothing else: no pipe, redirect, `;`, `&`, `(`,
#     `)`, newline, backtick or command substitution anywhere (even inside
#     double quotes), no unquoted glob or brace character (`* ? [ ] { } ~`),
#     no unquoted `$` (a $NAME base must be double-quoted, so the shell
#     cannot split its value into extra words), no `$` inside double quotes
#     except a plain $NAME or ${NAME} (a quoted "$@", "${a[@]}" or "$*" can
#     expand to zero or several words and re-pair the words after it), and no
#     empty word, so every word judged here is exactly one word the shell will
#     pass. Rules 2 and 3
#     therefore have nothing left to judge, so returning early cannot hide a
#     pipe or a redirect;
#   * the command word is curl itself, with no wrapper or assignment before it;
#   * every option is on an ALLOWLIST, so an option this code does not know
#     (--location-trusted, --proxy, -K, --next, -v, ...) means no exemption
#     rather than a pass. Flags: -s -S -f -g, --silent --show-error --fail
#     --fail-with-body --globoff --no-progress-meter --compressed
#     --create-dirs. Options with a value: -o/--output, -H/--header (never
#     an @file value), -A/--user-agent, -m/--max-time, --connect-timeout,
#     --retry, --max-filesize, --proto, and -X/--request only as GET.
#     -w/--write-out is NOT allowed: its %output{} directive writes a second
#     file anywhere (D403);
#   * exactly one -o/--output, and exactly one other word: the attachments
#     path with no query, fragment or percent-encoding, after a scheme and host
#     (an optional port) or a double-quoted $NAME / ${NAME} base; no other word mentions /api/;
#   * the target is an ABSOLUTE literal path: the project root as this hook
#     sees it, then .stride/attachments/<dir>/<file>, <dir> matching
#     [A-Za-z0-9_-]{1,64} and <file> 1-164 of [A-Za-z0-9._-] beginning and
#     ending with [A-Za-z0-9_-] (no trailing dot, which Windows strips), not
#     manifest.json in any letter case (APFS and NTFS fold case). A $NAME prefix is refused: the guard cannot know what the
#     shell running the command will expand it to (an unset $CLAUDE_PROJECT_DIR
#     writes to /.stride/...), so it cannot say where the file lands;
#   * neither .stride, .stride/attachments, <dir> nor the <file> itself is a
#     symlink, and .stride/attachments/.gitignore already exists as a regular
#     file, so a re-fetch never creates a tree that git would commit.
# Anything that misses a single rule is judged by Rules 1-3 exactly
# as before. Prints nothing; returns 0 only for an exempt command.
# stride-hook.ps1's Test-StrideAttachmentCurlExempt is its twin, rule for rule.
#
# The body is a SUBSHELL: it changes IFS and noglob, and the subshell puts
# both back on every return path, so no early return can leak `set -f` into
# the guard, and none can turn globbing back ON for a caller that had it off
# (the hand-written `set +f` on each return path did exactly that).
stride_guard_attachment_exempt() (
  local _cmd="$1" _words _w _expect="" _outs=0 _target="" _api=0 _pos=0 _url_ok=0
  local _root _rest _dir _file _cluster _ch _first=1 _oldifs="$IFS"
  [ "${#_cmd}" -le 4000 ] || return 1
  # Tokenise quote-aware. Exit status 1 means a shape this exemption never
  # admits (an operator, a substitution, a glob, an unterminated quote).
  _words=$(STRIDE_GX="$_cmd" LC_ALL=C awk '
    BEGIN {
      s = ENVIRON["STRIDE_GX"]; n = length(s); w = ""; have = 0; q = ""; bad = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\n" || c == "\r" || c == "`") { bad = 1; break }
        if (q == "s") { if (c == "\047") q = ""; else w = w c; continue }
        if (q == "d") {
          if (c == "\"") { q = ""; continue }
          if (c == "\\" && i < n) { d = substr(s, i + 1, 1)
            if (d == "\"" || d == "\\" || d == "$") { w = w d; i++; continue } }
          # Inside double quotes only a plain $NAME or ${NAME} is one word
          # for certain; "$@", "${a[@]}", "$*" and the rest are refused.
          if (c == "$" && substr(s, i + 1) !~ /^([A-Za-z_]|\{[A-Za-z_][A-Za-z0-9_]*\})/) { bad = 1; break }
          w = w c; continue
        }
        if (c == " " || c == "\t") {
          # An empty word ('' or "") is refused: the loop below could not
          # see it, and curl would treat it as a second URL.
          if (have && w == "") { bad = 1; break }
          if (have) { print w; w = ""; have = 0 }
          continue
        }
        have = 1
        if (c == "\047") { q = "s"; continue }
        if (c == "\"") { q = "d"; continue }
        if (c == "\\") { if (i < n) { w = w substr(s, i + 1, 1); i++ }; continue }
        # An unquoted $ is refused: the shell would split its expansion into
        # words this function never sees. A variable base must be quoted.
        if (index("|&;<>()*?[]{}~$", c) > 0) { bad = 1; break }
        w = w c
      }
      if (q != "") bad = 1
      if (have && w == "") bad = 1
      if (bad) exit 1
      if (have) print w
    }') || return 1
  _root=$(cd "${PROJECT_DIR:-.}" 2>/dev/null && pwd) || return 1
  IFS='
'
  set -f
  for _w in $_words; do
    IFS="$_oldifs"
    if [ "$_first" = "1" ]; then
      _first=0
      [ "$_w" = "curl" ] || return 1
      continue
    fi
    case "$_w" in */api/*) _api=$((_api + 1)) ;; esac
    if [ -n "$_expect" ]; then
      case "$_expect" in
        output) _target="$_w" ;;
        method) [ "$_w" = "GET" ] || return 1 ;;
        # curl reads -H @file as headers FROM that file; never allowed. A
        # value led by a quoted $NAME is refused too: the shell could expand
        # it to @file, and this function judges the word before expansion.
        header) case "$_w" in @* | '$'*) return 1 ;; esac ;;
      esac
      _expect=""
      continue
    fi
    case "$_w" in
      --output) _outs=$((_outs + 1)); _expect=output ;;
      --output=*) _outs=$((_outs + 1)); _target="${_w#--output=}" ;;
      --request) _expect=method ;;
      --request=*) [ "${_w#--request=}" = "GET" ] || return 1 ;;
      --silent | --show-error | --fail | --fail-with-body | --globoff \
        | --no-progress-meter | --compressed | --create-dirs) : ;;
      --header) _expect=header ;;
      --header=@* | --header='$'*) return 1 ;;
      --user-agent | --max-time | --connect-timeout \
        | --retry | --max-filesize | --proto) _expect=value ;;
      --header=* | --user-agent=* | --max-time=* | --connect-timeout=* \
        | --retry=* | --max-filesize=* | --proto=*) : ;;
      -) return 1 ;;
      -*)
        _cluster="${_w#-}"
        case "$_cluster" in -*) return 1 ;; esac
        while [ -n "$_cluster" ]; do
          _ch="${_cluster%"${_cluster#?}"}"
          _cluster="${_cluster#?}"
          case "$_ch" in
            s | S | f | g) : ;;
            o) _outs=$((_outs + 1))
               if [ -n "$_cluster" ]; then _target="$_cluster"; else _expect=output; fi
               break ;;
            X) if [ -n "$_cluster" ]; then
                 [ "$_cluster" = "GET" ] || return 1
               else _expect=method; fi
               break ;;
            # A value-taking short option consumes the rest of the cluster, or
            # the next word, so a value is never read as an option.
            H) case "$_cluster" in @* | '$'*) return 1 ;; esac
               [ -n "$_cluster" ] || _expect=header
               break ;;
            A | m) [ -n "$_cluster" ] || _expect=value
               break ;;
            *) return 1 ;;
          esac
        done
        ;;
      *)
        _pos=$((_pos + 1))
        if printf '%s' "$_w" | grep -Eq '^(https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})/api/tasks/[0-9]{1,20}/attachments/[0-9]{1,20}$'; then
          _url_ok=1
        fi
        ;;
    esac
    IFS='
'
  done
  IFS="$_oldifs"
  [ "$_first" = "0" ] && [ -z "$_expect" ] || return 1
  [ "$_outs" -eq 1 ] && [ "$_api" -eq 1 ] && [ "$_pos" -eq 1 ] && [ "$_url_ok" = "1" ] || return 1
  case "$_target" in
    "$_root"/.stride/attachments/*) _rest="${_target#"$_root"/.stride/attachments/}" ;;
    *) return 1 ;;
  esac
  _dir="${_rest%%/*}"
  _file="${_rest#*/}"
  [ "$_dir" != "$_rest" ] || return 1
  printf '%s' "$_dir" | grep -Eq '^[A-Za-z0-9_-]{1,64}$' || return 1
  # The name may not end in a dot: Windows strips trailing dots, so a
  # manifest.json. there opens the manifest (D403, kept twin with the ps1).
  printf '%s' "$_file" | grep -Eq '^[A-Za-z0-9_-]([A-Za-z0-9._-]{0,162}[A-Za-z0-9_-])?$' || return 1
  [ "$(printf '%s' "$_file" | tr 'A-Z' 'a-z')" != "manifest.json" ] || return 1
  [ ! -L "$_root/.stride" ] && [ ! -L "$_root/.stride/attachments" ] \
    && [ ! -L "$_root/.stride/attachments/$_dir" ] \
    && [ ! -L "$_root/.stride/attachments/$_dir/$_file" ] || return 1
  [ -f "$_root/.stride/attachments/.gitignore" ] \
    && [ ! -L "$_root/.stride/attachments/.gitignore" ] || return 1
  return 0
)

stride_guard_unsafe_reason() {
  _g_cmd="$1"

  # --- Cheap prefilter on the RAW text ------------------------------------
  # Both literals must appear somewhere before any work is done. This is a
  # prefilter ONLY -- it is deliberately run on the raw text, because a
  # legitimate `curl -sS "$U/api/tasks/next"` carries the endpoint inside
  # quotes and would be filtered out if this ran on the quote-blanked text.
  # It decides nothing on its own; the confirmation below is what decides.
  case "$_g_cmd" in *"/api/tasks/"*) : ;; *) return 1 ;; esac
  case "$_g_cmd" in *curl*) : ;; *) return 1 ;; esac

  # (W2522) The one sanctioned -o: a manual re-fetch of a task attachment into
  # .stride/attachments/. Judged on the whole command, and only a single
  # simple curl with no pipe or redirect can pass, so Rules 2 and 3 have
  # nothing left to judge when this returns early.
  if stride_guard_attachment_exempt "$_g_cmd"; then
    return 1
  fi

  # Heredoc bodies are payload, not command shape: a JSON body may legitimately
  # contain "-o" or the word jq. Strip them before judging.
  #
  # Bounded, because _stride_strip_heredocs runs a pure-bash quote walk that is
  # superlinear: measured on this tree, a quote-dense Stride curl costs 1.4s at
  # 2,052 characters, 8.1s at 4,052, 25.2s at 6,052 and 57.1s at 8,052 -- a
  # fitted exponent of about 2.7. A PreToolUse hook killed on the harness
  # timeout does NOT refuse; it fails OPEN, the one direction this guard must
  # never fail. The ceiling is set from that curve rather than as a round
  # number: 4,000 holds the walk near ten seconds, leaving headroom inside a
  # 60-second budget while staying far larger than any legitimate Stride API
  # curl (the documented completion call is a few hundred bytes). An earlier
  # revision used 20,000, which does not bound the work at all -- the budget is
  # already gone by roughly 8,300 characters.
  #
  # Past the ceiling the whole quote-aware pipeline is skipped -- BOTH the
  # heredoc strip and the quote blanking -- and the raw text is judged. Skipping
  # only the strip was wrong, and the comment that used to sit here ("can only
  # make the guard MORE likely to refuse, never less") was false: the blanking
  # scanner carries quote state, so an apostrophe left behind in an unstripped
  # heredoc body flips it and blanks a real -o on a later line. With no scanner
  # there is no state to flip, so the oversized path can only add matches --
  # monotone as a property of the code rather than as a claim about it. The cost
  # is that a -o inside a very large quoted payload false-positives above the
  # ceiling; that is the rare case, and a refusal carrying a clear message is
  # recoverable where a silent bypass is not.
  if [ "${#_g_cmd}" -gt 4000 ]; then
    _g_oversize=1
    _g_scan="$_g_cmd"
  else
    _g_oversize=0
    _g_scan=$(_stride_strip_heredocs "$_g_cmd")
  fi

  # A backslash-newline CONTINUATION is one command written over several lines,
  # so join those first -- splitting a continued curl at its line breaks would
  # shatter one command into fragments and lose the flag that follows.
  _g_joined=$(printf '%s' "$_g_scan" | awk '
    {
      if (buf != "") { line = buf $0 } else { line = $0 }
      buf = ""
      if (line ~ /\\$/) { buf = substr(line, 1, length(line) - 1) " "; next }
      print line
    }
    END { if (buf != "") print buf }')

  # Judge SHAPE only on the parts of the command outside quotes. A -d payload
  # may legitimately contain "-o" or the word jq, and a rule that fired on those
  # is one an agent learns to route around. Quoted spans are BLANKED rather than
  # deleted so offsets and adjacency are preserved and a flag cannot be
  # manufactured by splicing two sides of a removed string together. Backslash
  # escapes are modelled, matching _stride_quotes above.
  #
  # Tabs become spaces, but NEWLINES ARE KEPT: a newline is a command separator
  # in shell exactly as `;` is, and flattening it away was a real defect in both
  # directions -- it merged a curl with an unrelated neighbour (refusing a
  # compliant curl for a flag on the next line) AND hid a curl behind one (an
  # unrelated first line meant curl was never seen in command position, so an
  # unsafe curl on line two was allowed). awk works per line, so quote state
  # resets at each newline, which is the correct reading once continuations are
  # already joined above.
  if [ "$_g_oversize" = "1" ]; then
    # Stateless above the ceiling -- see the note above.
    _g_flat=$(printf '%s' "$_g_joined" | tr '\t' ' ')
  else
  _g_flat=$(printf '%s' "$_g_joined" | tr '\t' ' ' | awk '
    {
      out = ""; q = ""; n = length($0); i = 1
      while (i <= n) {
        c = substr($0, i, 1)
        if (q == "") {
          if (c == "\\") { out = out " "; i += 2; continue }
          if (c == "\047") { q = "s"; out = out " "; i++; continue }
          if (c == "\"")   { q = "d"; out = out " "; i++; continue }
          out = out c; i++
        } else if (q == "s") {
          if (c == "\047") q = ""
          out = out " "; i++
        } else {
          if (c == "\\") { out = out " "; i += 2; continue }
          if (c == "\"") q = ""
          out = out " "; i++
        }
      }
      print out
    }')
  fi

# A `>` the shell never reads as an operator, neutralised so no rule reads it as
# one either. `--data-urlencode n=a\>` carries a BACKSLASH-ESCAPED `>`: the shell
# passes it to curl as a literal character and redirects nothing. Both walks over
# the operator view used to take it for syntax, and the two failures point in
# opposite directions:
#
#   * the scope pass blanks the word AFTER a redirect operator, so an escaped `>`
#     standing just before the URL blanked the URL out of the scope view. With
#     the only endpoint gone the segment fell out of scope and the call was
#     PERMITTED -- and in this port that is the D306 shape
#     returning, because Rule 3 is the only rule that consults $_g_scope
#   * the redirect rule read the same character as a stdout redirect and REFUSED
#     a command that redirects nothing at all, which is the false positive that
#     teaches an agent to route around the guard.
#
# Both are fixed here rather than in either walk, because one neutralisation
# upstream cannot disagree with itself the way two independent escape tests can.
# ODD/EVEN MATTERS: `\>` is a literal `>`, but `\\>` is an escaped BACKSLASH
# followed by a real operator, so only an odd run of backslashes escapes the `>`.
# Counting the run is the whole difference between this and a `tr`.
#
# Length-preserving like every other pass over this view: the escaping backslash
# and the `>` become two spaces, so the raw/blanked pairing offsets still line up.
# Quote state is untouched -- a backslash is only ever blanked when a `>` follows
# it, never when a quote does.
#
# Fails OPEN to the unchanged text if awk is unavailable, matching the scope
# helper beside it: that restores the previous behaviour rather than inventing a
# new failure mode on a host the guard already could not fully serve.
_stride_guard_blank_escaped_gt() {
  STRIDE_EGT="$1" LC_ALL=C awk '
    BEGIN {
      s = ENVIRON["STRIDE_EGT"]; n = length(s); out = s; i = 1
      while (i <= n) {
        if (substr(s, i, 1) != "\\") { i++; continue }
        k = 0
        while (i + k <= n && substr(s, i + k, 1) == "\\") k++
        if ((k % 2) == 1 && i + k <= n && substr(s, i + k, 1) == ">") {
          out = substr(out, 1, i + k - 2) "  " substr(out, i + k + 1)
        }
        i = i + k
      }
      printf "%s", out
    }
  ' 2>/dev/null || printf '%s' "$1"
}

  # Neutralise every backslash-escaped `>` before either consumer sees it: the
  # Rule 3 scope walk below reads $_g_joined, and $_g_flat -- which Rule 3 itself
  # walks -- is derived from it above. One pass, both walks.
  _g_joined=$(_stride_guard_blank_escaped_gt "$_g_joined")

  # --- Rule 3 scope: is /api/tasks/ present OUTSIDE every redirect target? --
  # The prefilter above answers "does /api/tasks/ appear anywhere at all", on
  # the RAW text and for the reason stated there: a legitimate curl carries its
  # endpoint inside quotes. Rule 3 needs a strictly narrower answer, because
  # `curl https://example.com/x > /tmp/api/tasks/9/complete` is an ordinary curl
  # whose OUTPUT PATH resembles the API, and refusing it is the false positive
  # that teaches an agent to route around the guard.
  #
  # Computed ONCE, here, on $_g_joined -- heredoc bodies stripped and
  # continuations joined, but NOT quote-blanked. That basis is load-bearing.
  # Asking this question of the blanked SEGMENTS instead makes every Stride curl
  # whose URL is quoted invisible to Rule 3 -- which is the shape the skills
  # document, so the rule would have permitted precisely the call it exists to
  # refuse. Rules 1 and 2 never re-derive Stride-ness at all; they take it from
  # the prefilter and judge only shape on the blanked text. This is as close to
  # that structure as a rule about redirect TARGETS can get.
  #
  # Above the ceiling it is forced to 1, so the oversized path stays monotone
  # with the note above: it may only add matches, never remove one.
  _g_scope=1
  if [ "$_g_oversize" = "0" ]; then
    _g_scope=0
    _g_srest="$_g_joined"
    while : ; do
      case "$_g_srest" in *">"*) : ;; *) break ;; esac
      case "${_g_srest%%>*}" in */api/tasks/*) _g_scope=1; break ;; esac
      _g_srest="${_g_srest#*>}"
      # Drop this redirect's target word. Whatever follows it is judged on the
      # next pass, so a URL written after a redirect is still seen.
      _g_srest="${_g_srest#"${_g_srest%%[! |>]*}"}"
      case "$_g_srest" in *' '*) _g_srest="${_g_srest#* }" ;; *) _g_srest='' ;; esac
    done
    if [ "$_g_scope" = "0" ]; then
      case "$_g_srest" in */api/tasks/*) _g_scope=1 ;; esac
    fi
  fi

  # --- Split into COMMAND SEGMENTS ----------------------------------------
  # `;`, `&&` and `||` end one command and begin another. Judging the whole
  # string instead is how a flag belonging to an unrelated neighbour gets
  # attributed to the curl: `curl ... | tee r.json && gcc -o app` carries a -o
  # that is not curl's, and refusing it names a flag the agent's curl does not
  # have -- leaving no correct edit to make, which is exactly how a guard gets
  # switched off. A pipeline stays INSIDE its segment, because `| tee` and
  # `| jq` genuinely are part of the curl's own command.
  # Newline is already a separator in $_g_flat; turn the other three into one too.
  _g_segs=$(printf '%s' "$_g_flat" | sed 's/&&/\
/g; s/||/\
/g; s/;/\
/g')

  # Iterate segments without a pipeline, so no subshell swallows the verdict.
  _g_oldopts=$-
  _g_hit=''
  _g_oldifs=$IFS
  set -f
  # Split on newline into positional parameters, then restore IFS immediately.
  # The segment loop needs newline-only splitting; the TOKEN loop inside it
  # needs ordinary whitespace splitting, so IFS cannot stay newline for both --
  # leaving it set made every segment arrive as a single token and silently
  # disabled every refusal.
  IFS='
'
  set -- $_g_segs
  IFS=$_g_oldifs
  for _g_seg in "$@"; do
    [ -n "$_g_hit" ] && break

    # Is curl the actual COMMAND of some stage of this segment? A mere mention
    # is not enough -- that is what let `grep -o "curl.*/api/tasks/" f` and
    # `grep -rn "/api/tasks/" skills/ | grep curl` be refused as Stride curls.
    _g_is_curl=0
    _g_stage_rest="$_g_seg"
    while : ; do
      _g_stage="${_g_stage_rest%%|*}"
      case "$(stride_guard_cmd_word "$_g_stage")" in curl) _g_is_curl=1 ;; esac
      case "$_g_stage_rest" in *"|"*) _g_stage_rest="${_g_stage_rest#*|}" ;; *) break ;; esac
    done
    [ "$_g_is_curl" = "1" ] || continue

    # --- Rule 1: never -o / --output / -O ---------------------------------
    # Token-wise, because curl CLUSTERS short options and ATTACHES their values:
    # `-o out.json`, `-oout.json` and `-sSo out.json` are all the output flag.
    # `-O`/`--remote-name` is included deliberately: it likewise takes the body
    # off stdout, which is the failure this rule is about. Judging only a curl
    # segment is what makes including it safe -- `gcc -O2` and `rustc -O` are
    # different commands and are never reached.
    for _g_tok in $_g_seg; do
      case "$_g_tok" in
        --output|--output=*|--output/*) _g_hit=flag; break ;;
        --remote-name) _g_hit=remote; break ;;
        --*) : ;;
        -*)
          _g_cluster="${_g_tok#-}"
          _g_alpha=''
          while [ -n "$_g_cluster" ]; do
            case "$_g_cluster" in
              [A-Za-z]*) _g_alpha="$_g_alpha${_g_cluster%"${_g_cluster#?}"}"
                         _g_cluster="${_g_cluster#?}" ;;
              *) break ;;
            esac
          done
          case "$_g_alpha" in
            *o*) _g_hit=flag; break ;;
            *O*) _g_hit=remote; break ;;
          esac
          ;;
      esac
    done
    [ -n "$_g_hit" ] && break

    # --- Rule 2: never pipe into a transformer ----------------------------
    _g_rest="$_g_seg"
    while : ; do
      case "$_g_rest" in *"|"*) : ;; *) break ;; esac
      _g_rest="${_g_rest#*|}"
      _g_word=$(stride_guard_cmd_word "$_g_rest")
      for _g_t in $STRIDE_GUARD_TRANSFORMERS; do
        if [ "$_g_word" = "$_g_t" ]; then _g_hit=pipe; break; fi
      done
      [ -n "$_g_hit" ] && break
    done

    # --- Rule 3: never redirect stdout away from the pipeline --------------
    # A stdout redirect takes the body off stdout exactly as -o does, so it is
    # the same failure written in different syntax -- and it is the one form the
    # first two rules left open, which is how a completion curl written as
    # `curl ... /complete -d @p.json > resp.json` was permitted while the hook
    # went blind and the session ended with claimable work still in Ready.
    #
    # Judged by walking the segment left to right one '>' at a time with
    # parameter expansion only. No second scanner and no character loop: the
    # quote blanking above has already erased every '>' that was payload rather
    # than syntax, and a bash character walk is the cost the 4000-char ceiling
    # exists to bound. Above that ceiling this rule inherits the same stateless
    # raw-text scan Rules 1 and 2 do, for the same reason.
    #
    # A '>' is a STDOUT redirect UNLESS a file descriptor other than 1 stands as
    # its own word immediately before it -- which is exactly how the shell reads
    # it. `2>`, `2>>` and `2>&1` leave the body on stdout, so refusing them
    # would be a false positive, and a false positive here teaches an agent to
    # route around the guard rather than to fix the call. `>&2` IS refused: it
    # moves the body to stderr, which is the same blindness reached by a
    # different route, and it needs no special case, because it carries no fd
    # prefix and the plain path already has it.
    #
    # Whether this segment is a Stride call at all is NOT re-derived here --
    # $_g_scope answered that once, before the segment split, on unblanked text.
    # Deriving it from $_g_seg would be wrong: segments are quote-blanked, and a
    # legitimate curl quotes its endpoint.
    #
    # One residual false positive, stated rather than papered over: process
    # substitution as a stderr target -- `2> >(tee err.log)` -- is refused. A
    # space stands between its two '>' characters, so the second is judged on
    # its own and carries no fd. It is accepted: the shape is vanishingly rare
    # in a Stride API curl, and this guard is required to err on the refusing
    # side. `2> err.log` and `2>&1`, which are the shapes agents actually
    # write, are permitted.
    #
    # Guarded on an empty $_g_hit so a segment that already tripped Rule 1 or
    # Rule 2 keeps the message it renders today, and on $_g_scope so a redirect
    # TARGET that merely resembles an API path is not read as a Stride call.
    if [ -z "$_g_hit" ] && [ "$_g_scope" = "1" ]; then
      _g_rrest="$_g_seg"
      _g_adj=0
      while : ; do
        case "$_g_rrest" in *">"*) : ;; *) break ;; esac
        _g_before="${_g_rrest%%>*}"
        _g_rrest="${_g_rrest#*>}"
        # The second '>' of an fd-qualified `2>>` was already judged by the
        # first, and arrives with nothing standing between the two.
        if [ "$_g_adj" = "1" ] && [ -z "$_g_before" ]; then _g_adj=0; continue; fi
        _g_adj=0
        # Walk back over the digits written immediately before the '>'. Capped:
        # a pathological digit run costs a constant, and falling out of the cap
        # lands on the REFUSING side, the only direction this guard may err.
        _g_pre="$_g_before"
        _g_fd=''
        _g_fdn=0
        while [ "$_g_fdn" -lt 8 ]; do
          case "$_g_pre" in
            *[0-9]) _g_fd="${_g_pre#"${_g_pre%?}"}$_g_fd"
                    _g_pre="${_g_pre%?}"
                    _g_fdn=$((_g_fdn + 1)) ;;
            *) break ;;
          esac
        done
        if [ -n "$_g_fd" ]; then
          # Digits are only a file descriptor when they stand as their own word.
          # In `.../api/tasks/1>out.json` the 1 belongs to the URL, and the
          # shell redirects stdout there too.
          _g_lead="${_g_pre#"${_g_pre%?}"}"
          case "$_g_lead" in
            ''|' ')
              if [ "$_g_fd" != "1" ]; then _g_adj=1; continue; fi
              ;;
          esac
        fi
        _g_hit=redirect
        break
      done
    fi
  done
  case "$_g_oldopts" in *f*) : ;; *) set +f ;; esac

  case "$_g_hit" in
    flag)   printf 'flag';   return 0 ;;
    remote) printf 'remote'; return 0 ;;
    pipe)   printf 'pipe';   return 0 ;;
    redirect) printf 'redirect'; return 0 ;;
  esac
  return 1
}

# Refuse the pending Bash call with $1, a STATIC message: the block decision on
# stdout, the same text on stderr, exit 2.
stride_guard_refuse() {
  # The reason is a static string chosen by the caller, so no caller-controlled
  # data is interpolated -- but "static" is not the same as "needs no escaping":
  # every message quotes the tee path, so the value carries literal double quotes
  # that would close the JSON string early. Escaping them here is what keeps the
  # no-jq path emitting the same valid, compact object the jq path does.
  if [ "$HAS_JQ" != "true" ] \
    || ! printf '%s' "$1" | jq -Rsc '{decision:"block",reason:.}' 2>/dev/null; then
    printf '{"decision":"block","reason":"%s"}\n' "${1//\"/\\\"}"
  fi
  printf 'stride-hook: %s\n' "$1" >&2
  exit 2
}

if [ "$PHASE" = "pre" ]; then
  STRIDE_GUARD_KIND=$(stride_guard_unsafe_reason "$COMMAND" || true)
  if [ -n "$STRIDE_GUARD_KIND" ]; then
    if [ "$STRIDE_GUARD_KIND" = "remote" ]; then
      STRIDE_GUARD_MSG="Refused: this Stride API curl uses -O/--remote-name, which writes the body to a file instead of stdout. The Stride hook reads that response to capture your file diff and refresh the env cache, so the diff is dropped silently and the task completes with an empty changed_files and no error. The rule is stated for -o/--output, and -O is refused for the same reason rather than as a separate rule: it takes the body off stdout. Use: curl ... | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
    elif [ "$STRIDE_GUARD_KIND" = "flag" ]; then
      STRIDE_GUARD_MSG="Refused: this Stride API curl uses -o/--output, which removes the response from stdout. The Stride hook reads that response to capture your file diff and refresh the env cache, so hiding it drops the diff silently and the task completes with an empty changed_files and no error. Convention: never -o/--output, never pipe into a transformer (jq, head, awk, grep, sed), always pipe into tee -- this guard refuses the first two and cannot require the third. Use: curl ... | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
    elif [ "$STRIDE_GUARD_KIND" = "redirect" ]; then
      STRIDE_GUARD_MSG="Refused: this Stride API curl redirects stdout away from the pipeline (>, >>, 1>, &>, &>>, >| or >&2), which removes the response from stdout. The Stride hook reads that response to capture your file diff and refresh the env cache, so the diff is dropped silently and the task completes with an empty changed_files and no error. Redirecting stderr alone is fine: 2> and 2>&1 leave the body on stdout, and stdout is the only stream the hook reads. Use: curl ... | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
    else
      STRIDE_GUARD_MSG="Refused: this Stride API curl pipes into a transformer (jq, head, awk, grep or sed), which alters or truncates what the Stride hook reads from stdout. The hook needs the response verbatim to capture your file diff and refresh the env cache, so the diff is dropped silently and the task completes with an empty changed_files and no error. tee is the one blessed pipe, because it passes stdout through unchanged. Use: curl ... | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
    fi
    stride_guard_refuse "$STRIDE_GUARD_MSG"
  fi
fi

# --- Determine which Stride hook to run (D220) ---
# Routing:
#   post + /api/tasks/claim        → before_doing
#   pre  + /api/tasks/:id/complete → after_doing  (blocks completion if it fails)
#   post + /api/tasks/:id/complete → before_review
#   post + /api/tasks/:id/mark_reviewed → after_review
#
# stride_route_command is the ONLY place the command text is inspected for
# routing: it requires the call to actually ISSUE the request (client in command
# position, endpoint as the tail of a URL in argument position, matching method)
# rather than merely mention it. The after-goal gate below reads its published
# STRIDE_ROUTE_ENDPOINT so the two cannot drift.

stride_route_command "$PHASE" "$COMMAND"
HOOK_NAME="$STRIDE_ROUTE_HOOK"

# (W1453) Set when an after_goal entry is routed; defers the after_review
# env-cache cleanup so the agent can still read GOAL_* for the follow-up PATCH.
AFTER_GOAL_ROUTED=false

# (D481) The router reads one lifecycle call per command, so a command that sends
# two or more is refused here, before anything is sent, whether or not its first
# call was routed: the calls after the first would skip their sections and lose
# their diffs with no error. The message is static and never echoes the command.
if [ "$PHASE" = "pre" ] && [ "$(stride_lifecycle_call_count "$COMMAND")" -ge 2 ]; then
  stride_guard_refuse "Refused: this command sends more than one Stride lifecycle call (claim, complete or mark_reviewed). The Stride hook routes one call per command, so every call after the first would skip its hook sections and lose its changed_files diff with no error. Nothing was sent. Send each call as its own command, one Bash call each, and read its response before sending the next. Use: curl -sS -X PATCH \"\$STRIDE_API_URL/api/tasks/<id>/complete?response_view=slim\" -H \"Authorization: Bearer \$T\" -H 'Content-Type: application/json' -d @payload.json | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
fi

# (D473) A lifecycle call the router could not read is refused here, before it is
# sent: letting it through skips its sections and loses its diff with no error.
if [ "$PHASE" = "pre" ] && [ -z "$STRIDE_ROUTE_ENDPOINT" ] \
  && [ -n "$(stride_unrouted_lifecycle "$COMMAND")" ]; then
  stride_guard_refuse "Refused: this command sends a Stride lifecycle call (claim, complete or mark_reviewed) in a form the Stride hook cannot route, so its hook sections would be skipped and its changed_files diff lost with no error. Nothing was sent. The usual causes are a command substitution in the URL, a substitution or a multi-line payload before the URL, quotes inside an earlier substitution, and an apostrophe in a comment. Put the URL before the payload, as a literal or as a quoted variable base followed by the literal path, keep the payload in a file, and read any other value from a helper script in its own unquoted assignment first. Use: T=\$(/path/to/token.sh); curl -sS -X PATCH \"\$STRIDE_API_URL/api/tasks/<id>/complete?response_view=slim\" -H \"Authorization: Bearer \$T\" -H 'Content-Type: application/json' -d @payload.json | tee \"\$CLAUDE_PROJECT_DIR/.stride/.last-api-response.json\""
fi

# (D484) A completion whose payload file the server would refuse with a 422 is
# refused here, before after_doing runs: a refused completion has still run its
# after_doing, whose section often commits, so each retry lands on a new commit.
# The message names only field paths, never a payload value. (W3028) A payload
# file that is missing, or empty (no character but blanks), is left for the
# server to judge, as it was before this guard: neither is a field to name.
if [ "$PHASE" = "pre" ] && [ "$STRIDE_ROUTE_HOOK" = "after_doing" ] && [ "$HAS_JQ" = "true" ]; then
  _cp_cwd=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
  _cp_file=$(stride_completion_payload_file "$COMMAND" "${_cp_cwd:-$PROJECT_DIR}")
  if [ -n "$_cp_file" ] && [ -f "$_cp_file" ] && grep -q '[^[:space:]]' "$_cp_file" 2>/dev/null; then
    _cp_bad=$(stride_completion_payload_problems "$_cp_file")
    if [ -n "$_cp_bad" ]; then
      stride_guard_refuse "Refused: the Stride server would refuse this completion's payload with a 422, and a refused completion still runs after_doing, which often commits. Nothing was sent and no hook ran. Fix: $_cp_bad. An explorer_result or reviewer_result with dispatched false takes a reason from: no_subagent_support, small_task_0_1_key_files, trivial_change_docs_only, self_reported_exploration, self_reported_review. A workflow_steps entry needs a name; dispatched true needs an integer duration_ms, dispatched false a reason; a reason_code is one of: decision_matrix_skip, ran_inline, hook_body_empty, subsumed_by_task_spec, folded_into_prior_step, matrix_deviation."
    fi
  fi
fi

# Not a Stride API call — exit cleanly
if [ -z "$HOOK_NAME" ]; then
  exit 0
fi
# (W1454) Commands now run as `bash -c` children rather than in-shell eval,
# so the documented "section observes $HOOK_NAME" contract needs the export
# (the after_goal route already exports its override).
export HOOK_NAME

# (W1609) Persist THIS call's response to the canonical file before the claim
# env-cache refresh and env forwarding read it, so both resolve the current
# call's data (file-first) rather than a stale prior-call file. A no-op when the
# stdout is truncated (leaves any out-of-band tee/--output copy intact) or when
# this is a pre-phase call with no tool_response yet.
if [ "$PHASE" = "post" ]; then
  # (D511) First take the claim reply out of whatever else the command printed.
  [ "$HOOK_NAME" != "before_doing" ] || normalize_claim_output
  capture_canonical_response "$INPUT"
fi

# --- Environment variable caching ---
# After a successful claim (before_doing), extract task metadata from the API
# response and cache it. All subsequent hooks load the cache so .stride.md
# commands can reference $TASK_IDENTIFIER, $TASK_TITLE, etc.

if [ "$HOOK_NAME" = "before_doing" ]; then
  # (W1609) Resolve the claim response through the ONE shared resolver
  # (extract_response_payload): canonical response file first, then the
  # tool_response.stdout unwrap, then the W1086 persisted-output file. This is
  # the same resolver after_goal detection and env forwarding use, so a
  # harness-truncated claim stdout no longer diverges — when a canonical
  # response file is present (the capture above, a curl tee, or D119) the full
  # task JSON is recovered and the task identity stays correct.
  #
  # (D142) This block refreshes IDENTITY only. TASK_BASE_REF is deliberately
  # NOT written here: the ## before_doing section has not run yet, and its
  # `git pull` moves HEAD — a base captured now would anchor the diff at the
  # PRE-pull commit and span another clone's pulled work (D132/W1678).
  # finalize_before_doing writes the base (and the dirty baseline) after the
  # section finishes.
  TASK_JSON=""
  if [ "$HAS_JQ" = "true" ]; then
    _claim_payload=$(extract_response_payload "$INPUT")
    if [ -n "$_claim_payload" ]; then
      if echo "$_claim_payload" | jq -e '.data.id' > /dev/null 2>&1; then
        TASK_JSON=$(echo "$_claim_payload" | jq -c '.data' 2>/dev/null)
      elif echo "$_claim_payload" | jq -e '.id' > /dev/null 2>&1; then
        TASK_JSON="$_claim_payload"
      fi
    fi
  fi

  # (D226) Whether THIS call's OWN response proved the task identity — which
  # is a stricter question than whether an identity was resolved at all, and
  # the distinction is load-bearing. The shared resolver prefers the canonical
  # response file, and that file SURVIVES ACROSS CALLS. So a nested claim
  # whose stdout is truncated resolves the PREVIOUS claim's payload and
  # reports the outer task's id. Stamping ownership from that is worse than
  # not stamping: it overwrites the outer task's record with the nested
  # claim's HEAD and then vouches for it, so the owner MATCHES at completion,
  # the refusal never fires, and the outer task uploads a purely foreign diff
  # — W2066 exactly. Measured, not theorised; review caught it.
  #
  # Identity refresh itself is unchanged, so D118/W1609 truncation recovery
  # still works. Only the ownership stamp is gated, and the cost of withholding
  # it is nil: the task falls back to the shared TASK_BASE_REF, which on its
  # own claim is genuinely its own base.
  # The gate compares IDS, not mere presence. Proving that this call carried
  # some id is weaker than proving it carried the SAME id that reached
  # TASK_ID: if capture_canonical_response's write fails (an unwritable
  # .stride/) while this call's stdout is valid JSON, a presence test passes
  # while TASK_ID still holds the PREVIOUS task's — the original defect shape.
  TASK_IDENTITY_REFRESHED=0
  ATTACHMENT_TASK_JSON=""
  TASK_OWNER_ID=""
  # (W3188) The claim's claim_id, kept as TASK_CLAIM_ID for the heartbeat.
  # Taken only from THIS call's own payload, and only once the gate below has
  # proved that payload is the task TASK_ID will name, so the cached pair can
  # never be one task's id with another claim's id. It sits at the envelope
  # root beside `hook`, not under `data`. An older server sends none, and then
  # no key is written and no heartbeat goes out.
  _claim_id=""
  _own_call_payload=$(unwrap_tool_response "$INPUT" 2>/dev/null || true)
  if [ -n "$TASK_JSON" ]; then
    _own_call_id=$(echo "$_own_call_payload" | jq -r '.data.id // .id // empty' 2>/dev/null || true)
    _resolved_id=$(echo "$TASK_JSON" | jq -r '.id // empty' 2>/dev/null || true)
    if [ -n "$_own_call_id" ] && [ "$_own_call_id" = "$_resolved_id" ]; then
      TASK_IDENTITY_REFRESHED=1
      # (D226) Carry the VALIDATED id forward in-process. The stamp must not
      # be re-read from TASK_ID later: that value comes from the cache, which
      # is sourced AFTER the identity rewrite, so the two agree only when that
      # write landed. When it does not — a read-only project dir, ENOSPC —
      # TASK_ID is still the previous task's while this claim writes its own
      # base, which re-creates the original silent-foreign-diff hole through
      # the very helper added to make writes safe. Measured; review caught it.
      TASK_OWNER_ID="$_resolved_id"
      _claim_id=$(printf '%s' "$_own_call_payload" | jq -r 'if (type == "object") and ((.claim_id | type) == "number") and .claim_id > 0 and ((.claim_id | floor) == .claim_id) then (.claim_id | tostring) else empty end' 2>/dev/null || true)
      case "$_claim_id" in '' | *[!0-9]*) _claim_id="" ;; esac
      # (W2248) Only a claim whose own response proved the identity writes the
      # task file; see write_task_file. TASK_JSON is already `jq -c '.data'`.
      write_task_file "$TASK_JSON"
      # (W2522) The attachment list is read from THIS call's own payload --
      # the one the gate above just proved -- never from TASK_JSON, which the
      # shared resolver takes from the canonical response file first. The ids
      # agree here, but that file can still be a stale copy of this same task
      # when this call's capture write failed. Exactly one JSON value, or none.
      # (D403) attachment_null_inexact_sizes first, so jq never gets to
      # normalise a byte_size literal the plan has to refuse.
      ATTACHMENT_TASK_JSON=$(printf '%s' "$_own_call_payload" | attachment_null_inexact_sizes | jq -cs '
        if length == 1 then .[0] else empty end
        | if (.data? | type) == "object" and (.data.id? // null) != null then .data
          elif type == "object" and (.id? // null) != null then .
          else empty end' 2>/dev/null || true)
    fi
    # (D226) This rewrite TRUNCATES the cache, so carry the per-task base-ref
    # records across it. Without this a nested claim erases the outer task's
    # anchor here — before finalize_before_doing ever runs — and the isolation
    # fix would protect nothing. The shared TASK_BASE_REF / _TRUSTED / _OWNER
    # keys are still dropped, exactly as D142 requires.
    # (D236) The per-task HEAD records have to survive for exactly the same
    # reason — and they are useless without their partner: a base says where a
    # nested task started, the head says where it stopped, and attribution
    # needs BOTH. Dropping them here is precisely how the first version of the
    # D226 fix silently reverted to over-collecting.
    # (D255) The owned-commit records ride with the head records — same bug
    # class.
    # (D268) The old three independent `tail -n 20` pipelines here evicted the
    # oldest record per family — structurally the still-open outer task's own
    # anchor once 20 nested claims had rewritten the cache, which is exactly
    # the erasure the D226 comment above promises to prevent, just 20 claims
    # later. Eviction is now per-window and open-window-aware, shared with
    # finalize_before_doing, and (D274) no longer caps open windows by count
    # at all — this call site is the one that reserves nothing, so before D274
    # it was the one whose cap fired at 20 rather than 19 — see
    # select_kept_window_records for the decided
    # policy and the family-desync answer (head/owned live and die with their
    # base; a half-bounded window can no longer be produced by the cap).
    # (D287 r2) Same rule as finalize_before_doing: an unparseable cache skips
    # the rebuild rather than committing one with every window record dropped.
    #
    # A parse failure here is a TORN WRITE, never an injection. Every writer
    # into this cache balances its quotes — jq `@sh` and sq_escape both render
    # an embedded quote as '\'' — so no server-supplied value can leave the
    # file unterminated. The reachable causes are the non-atomic append
    # fallback interrupted by a budget kill, or a missing awk. That is why
    # preserving the previous cache is the right answer rather than a risk:
    # the corrupt state is not attacker-shaped, and the records being preserved
    # are this checkout's real anchors.
    _kept_window_rebuild=1
    _kept_window_records=$(select_kept_window_records) || _kept_window_rebuild=0
    # (D273) Carry each KEPT window's claim-time stamp through the rebuild.
    # This branch emits ONLY the selector's three families plus the six fixed
    # identity keys, so without this every TASK_BASE_AT_ line is erased at the
    # very next claim — every surviving open window would then read as
    # unstamped, the predicate would retire live windows wholesale, and the
    # D255 nesting 23u/23w pin would stop narrowing. Eviction policy is
    # untouched: which windows survive is still decided entirely by
    # select_kept_window_records, and this only lets a newer family follow the
    # decision it already made.
    _kept_window_stamps=""
    while IFS= read -r _kept_line; do
      case "$_kept_line" in
        TASK_BASE_REF_*) : ;;
        *) continue ;;
      esac
      _kept_id="${_kept_line%%=*}"
      _kept_id="${_kept_id#TASK_BASE_REF_}"
      case "$_kept_id" in
        "" | TRUSTED | OWNER | UNPROVEN) continue ;;
      esac
      # Same sanitizer + shape-checked reader + re-emit as the finalize
      # carry-forward, and the same two families: the claim stamp AND the
      # narrowing verdict, which another task may still need for a self-heal
      # that has not run yet. finalize_before_doing drops self's verdict
      # immediately after this; see its comment for why carrying other tasks'
      # matters and why a copied grep hit is not safe.
      _kept_key=$(task_base_at_key "$_kept_id")
      if [ -n "$_kept_key" ] && _kept_stamp=$(read_task_record "$_kept_key"); then
        [ -n "$_kept_stamp" ] && _kept_window_stamps="${_kept_window_stamps}${_kept_key}=$(sq_escape "$_kept_stamp")"$'\n'
      fi
      _kept_key=$(task_narrowed_key "$_kept_id")
      if [ -n "$_kept_key" ] && _kept_stamp=$(read_task_record "$_kept_key"); then
        _kept_window_stamps="${_kept_window_stamps}${_kept_key}=$(sq_escape "$_kept_stamp")"$'\n'
      fi
    done <<< "$_kept_window_records"
    # Values are single-quote escaped via sq_escape (W1453) so titles with
    # spaces, quotes, or dollar signs survive the `set -a` sourcing without
    # any shell interpretation.
    #
    # (D287 r2) Skipped entirely when the selector could not parse the cache.
    # This claim then records no base of its own, which lands on the documented
    # unproven-base path: select_task_snapshot_base REFUSES rather than
    # attributing a wrong diff.
    #
    # (r3) That is the right trade but it is NOT self-healing, and an earlier
    # version of this comment said it was. Nothing on the claim path repairs a
    # torn cache: the next claim reads the same unparseable file, skips the
    # rebuild again and records no base again, and the `_preserved` fallback
    # below keeps the torn file rather than replacing it. The only unconditional
    # deletion is the after_review cleanup, which is itself skipped when
    # after_goal rode the response. So the honest statement is: every affected
    # task REFUSES rather than uploading a wrong diff, and it keeps refusing
    # until someone removes the cache. Refusal is recoverable; erasing every
    # other task's anchor is not.
    if [ "$_kept_window_rebuild" = 0 ]; then
      printf 'stride-hook: skipping the env-cache rebuild; the previous cache is kept intact\n' >&2
    else
    {
      [ -n "$_kept_window_records" ] && printf '%s\n' "$_kept_window_records"
      [ -n "$_kept_window_stamps" ] && printf '%s' "$_kept_window_stamps"
      echo "TASK_ID=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.id // empty')")"
      echo "TASK_IDENTIFIER=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.identifier // empty')")"
      # (D281) RULING, multi-line values: bash does NOT flatten, and must not
      # start. `source` reassembles a quoted value across newlines, and a
      # TASK_DESCRIPTION legitimately carries them for sections to consume;
      # flattening would be a user-visible regression on the shipping executor
      # for no security gain. The PowerShell twin DOES flatten its own writes,
      # deliberately — ConvertTo-FlatEnvValue is half of what closed D280's
      # BASH_ENV route, and .NET readers honour terminators bash does not. That
      # asymmetry is permanent and must not be copied back here. It is a CONTENT
      # divergence, not a PRESENCE one: both readers present a TASK_TITLE either
      # way. The full ruling is above Write-EnvCache in stride-hook.ps1.
      echo "TASK_TITLE=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.title // empty')")"
      echo "TASK_STATUS=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.status // empty')")"
      echo "TASK_COMPLEXITY=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.complexity // empty')")"
      echo "TASK_PRIORITY=$(sq_escape "$(echo "$TASK_JSON" | jq -r '.priority // empty')")"
      if [ -n "$_claim_id" ]; then
        echo "TASK_CLAIM_ID=$(sq_escape "$_claim_id")"
      fi
    } | write_env_cache || true
    fi
  elif [ -f "$ENV_CACHE" ]; then
    # (W1086/D142) No parseable response and no usable persisted file: keep
    # the existing TASK_ identity lines (a later completion can still recover
    # TASK_ID) but STRIP the inherited TASK_BASE_REF (and its trust marker)
    # NOW — even if this process dies before finalize_before_doing rewrites
    # it, a base from a previous task or session must never survive a claim.
    # (D226) TASK_BASE_REF_OWNER goes with the base it stamps — leaving it
    # behind would let a stripped cache still claim ownership. The per-task
    # TASK_BASE_REF_<id> records are deliberately kept: they belong to tasks
    # other than this claim and are the whole point of the isolation.
    # (D273) TASK_BASE_AT_ and TASK_NARROWED_ are both KEPT here, like the
    # per-task base records this branch already keeps and for the same reason:
    # they belong to OTHER tasks. This branch could not identify the claiming
    # task, so it cannot single out self's record — and a blanket strip is the
    # wrong trade, because it would destroy the verdict of a task still waiting
    # to self-heal, leaving its retry to re-derive the D255 gate and narrow a
    # snapshot that captured wide. finalize_before_doing drops self's own
    # verdict on the proven path.
    #
    # (D259) This is an ALLOW-list, and it used to be a four-key deny-list —
    # which meant the comment above and the code disagreed. The comment says
    # "keep the existing TASK_ identity lines"; the code kept everything that
    # was not one of four TASK_BASE_REF keys, so GOAL_*, BOARD_*, COLUMN_* and
    # AGENT_NAME all crossed the window boundary. Measured: a cache holding
    # GOAL_ID='6', two contradictory GOAL_TITLE lines and BOARD_ID='3' still
    # held all four after an unparseable claim. A fresh task window then opened
    # with the PREVIOUS goal's identity exported to every hook and agent
    # command in it — a goal-status PATCH aimed at a goal this task does not
    # belong to.
    #
    # The parseable branch above emits exactly the five per-task record
    # families plus six fixed TASK_ identity keys, and nothing else. The two
    # branches are two ways of surviving the same event, so they owe the same
    # guarantee; this list is that branch's emitted set, which is why it is
    # written as an allow-list rather than a deny-list with a fifth key added.
    # A deny-list here also has to be extended every time a family is added and
    # is silently wrong until someone notices — the accumulation that left
    # TASK_HEAD_REF unfenced through three defects until D258.
    #
    # What clearing GOAL_*/BOARD_*/COLUMN_*/AGENT_NAME actually costs, stated
    # accurately: on THIS branch nothing refills them. The branch runs because
    # the response did not parse, so extract_hook_env yields nothing and
    # apply_env_lines is a no-op — BOARD_*, COLUMN_*, AGENT_NAME,
    # TASK_DESCRIPTION and TASK_NEEDS_REVIEW are simply ABSENT for the whole
    # flaky window, including in the ## before_doing section that runs next.
    # They return on the next successful API response, because all five hooks
    # carry AGENT_NAME/BOARD_*/COLUMN_* in their env.
    #
    # That is the right trade, and absent is the point rather than a
    # side-effect: a section reading BOARD_NAME during a flaky window should
    # see nothing rather than the PREVIOUS window's board. GOAL_* is stronger
    # still — it is supplied only on after_goal and never at claim time, so a
    # surviving value could not be corrected by any later response in this
    # window, which is why the parseable path already drops it.
    #
    # THE SCAN IS QUOTE-AWARE for the same reason D257's is: values reach this
    # cache through apply_env_lines, TASK_DESCRIPTION routinely contains
    # newlines, and a line-based allow-list would keep a record's first line
    # and drop its continuations — or keep an orphaned continuation of a record
    # it dropped. Records are identified by shell-quoting state; a line starts
    # a record only when the scanner is outside quotes, and continuation lines
    # inherit their record's decision. It fails closed: EOF while still inside
    # a value means the sq_escape invariant was violated, so it falls back to
    # the previous deny-list behaviour, which over-preserves (today's bug)
    # rather than dropping a record it could not parse.
    # (D288) Matched with key_of/has_prefix rather than regexes on $0. This is
    # the PRIMARY branch, and it was the last cache filter still using a regex:
    # on a cache holding a byte >= 0x80 in a UTF-8 locale awk aborts with
    # "towc: multibyte conversion failure", which would send every such claim
    # down the fallback below forever. That degrades safely (the fallback
    # over-preserves) but it is not what this branch is for, and it made the
    # decision document's "every cache filter matches with index/substr" claim
    # untrue. The keep-set is unchanged: the six fixed identity keys, plus the
    # five per-task families, minus the three shared TASK_BASE_REF_ flags.
    if ! _preserved=$(awk -v q="'" "$CACHE_KEY_AWK_FNS"'
      function scan(s,   i, c) {
        for (i = 1; i <= length(s); i++) {
          c = substr(s, i, 1)
          if (inq) { if (c == q) inq = 0 }
          else if (esc) { esc = 0 }
          else if (c == "\\") { esc = 1 }
          else if (c == q) { inq = 1 }
        }
      }
      function keep_key(k) {
        # (W3188) TASK_CLAIM_ID is deliberately NOT kept: this branch could
        # not read the new claim, so a surviving id would belong to the claim
        # this one replaced, and the heartbeat would post for a stale claim.
        if (k == "TASK_ID" || k == "TASK_IDENTIFIER" || k == "TASK_TITLE" \
            || k == "TASK_STATUS" || k == "TASK_COMPLEXITY" || k == "TASK_PRIORITY") return 1
        if (k == "TASK_BASE_REF_TRUSTED" || k == "TASK_BASE_REF_OWNER" \
            || k == "TASK_BASE_REF_UNPROVEN") return 0
        # The regex required at least one character after the family prefix
        # (`_[A-Za-z0-9_]+=`), so a bare `TASK_OWNED_=` was never kept.
        if (has_prefix(k, "TASK_BASE_REF_") && length(k) > length("TASK_BASE_REF_")) return 1
        if (has_prefix(k, "TASK_HEAD_REF_") && length(k) > length("TASK_HEAD_REF_")) return 1
        if (has_prefix(k, "TASK_OWNED_") && length(k) > length("TASK_OWNED_")) return 1
        if (has_prefix(k, "TASK_BASE_AT_") && length(k) > length("TASK_BASE_AT_")) return 1
        if (has_prefix(k, "TASK_NARROWED_") && length(k) > length("TASK_NARROWED_")) return 1
        return 0
      }
      BEGIN { inq = 0; esc = 0; keep = 0 }
      {
        if (!inq) { keep = keep_key(key_of($0)) }
        scan($0)
        if (keep) print
      }
      END { if (inq) exit 1 }
    ' "$ENV_CACHE" 2>/dev/null); then
      # (D288) awk for the same reason as the writer sites, and this one bites
      # harder than they do: an empty result here does not commit a short cache,
      # it takes the else branch below and DELETES the cache outright. This is
      # the fallback for the quote-aware scan above having failed to parse, so
      # it stays a plain line filter - what it must not stay is a grep that can
      # decline to read the file at all.
      # (D288) Same distinction as finalize_before_doing, and the stakes are
      # higher: the else branch below deletes the cache. Only a filter that
      # RAN and found nothing may reach it.
      if ! _preserved=$(drop_shared_base_records); then
        _preserved=""
        _preserved_failed=1
      fi
    fi
    if [ -n "$_preserved" ]; then
      printf '%s\n' "$_preserved" | write_env_cache || true
    elif [ "${_preserved_failed:-0}" = 1 ]; then
      printf 'stride-hook: could not filter the env cache; keeping the previous cache rather than deleting it\n' >&2
    else
      rm -f "$ENV_CACHE" 2>/dev/null || true
    fi
  fi

  # (D511) Say so when this claim ends without its id: TASK_ID can still look
  # right (it may come from the canonical response file), which hid the loss.
  CLAIM_WARNING_DUE=false
  if [ "$PHASE" = "post" ] && claim_id_was_lost "$_claim_id"; then
    CLAIM_WARNING_DUE=true
  fi

  # A claim always opens a new task window: clear the previous task's
  # snapshot, upload state (W1094 — a stale 2xx would suppress the
  # before_review self-heal retry), and dirty baseline unconditionally.
  rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-diff-upload-state" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-dirty-baseline" 2>/dev/null || true
  # (D234) The durable hook results belong to the task window too. They carry
  # no task id, and the documented reader rule only covers ABSENCE ("no file
  # means the section was empty, keep 0") — so a file left behind by the
  # previous task is indistinguishable from this task's own. That is reachable,
  # not theoretical: swapping .stride.md to plugin mode empties every section,
  # so this task writes nothing and the previous task's figure survives to be
  # read as this one's. Clearing here makes absence mean what the reader is
  # told it means.
  stride_dir_ok && rm -f "$PROJECT_DIR"/.stride/.hook-result-*.json 2>/dev/null || true
  # (W2123) The loop state belongs to the task window too, and it is the one
  # file whose staleness has teeth: it exists so a Stop gate can refuse to end
  # a session on an un-followed completion, so a record left over from the
  # PREVIOUS task would fire that gate on work that is already done. A claim is
  # exactly the event that proves the completion was followed.
  #
  # The clear is UNCONDITIONAL, and that is a decision rather than an oversight.
  # Preserving the record on a FAILED claim was implemented and then reverted:
  # the claim that fails most often is the one against an empty ready queue,
  # which is how essentially every session ends. A record preserved there is
  # byte-identical to one left by an agent that completed and never claimed at
  # all — yet a gate must refuse in the second case and must not in the first,
  # and none of the four keys can tell them apart. That is the same false gate
  # this file exists to avoid, reached through the failed-claim branch instead.
  # An over-eager clear costs only a missed gate, and missed is the safe side.
  #
  # The removal is best-effort but NOT silent: a clear that fails leaves a
  # stale record, the one direction this design calls dangerous, so it is
  # announced. The sibling artefacts above are cleared silently because their
  # staleness is benign; this one's staleness is the whole point of the task.
  # (W2125) The recorded terminal state belongs to the task window too: a claim
  # is precisely the event that proves a halt was resumed or an error resolved,
  # and a record surviving one would silently disable the Stop gate in every
  # later session. Cleared unconditionally, like its siblings above.
  stride_dir_ok && rm -f "$PROJECT_DIR/.stride/.terminal-state.json" 2>/dev/null || true
  if [ -e "$LOOP_STATE_FILE" ]; then
    rm -f "$LOOP_STATE_FILE" 2>/dev/null || true
    if [ -e "$LOOP_STATE_FILE" ]; then
      printf 'stride-hook: could not clear the loop state at %s; a stale completion record remains\n' \
        "$LOOP_STATE_FILE" >&2
    fi
  fi
fi

# Load cached env vars if available (all hooks benefit from this)
if [ -f "$ENV_CACHE" ]; then
  # (D287, D600) Only the known names, and each value as data: see
  # filter_cache_records and load_env_cache. A broken cache loads nothing.
  load_env_cache
fi

# (W1453) Forward the server-supplied hook env for the routed hook. The
# response's hook entry (singular `.hook` on claim, `.hooks[]` on complete/
# mark_reviewed) carries the authoritative env block. Applied AFTER the cache
# load so server-supplied keys override stale cached values; keys the server
# does not supply keep their cached values. PreToolUse (pre phase) has no
# tool_response yet, so this is post-only.
RESPONSE_PAYLOAD=""
if [ "$PHASE" = "post" ]; then
  RESPONSE_PAYLOAD=$(extract_response_payload "$INPUT")
  apply_env_lines "$(extract_hook_env "$RESPONSE_PAYLOAD" "$HOOK_NAME")"
fi

# (W1094) Verify-and-retry the changed_files upload before the primary
# before_review section runs — fresh PostToolUse budget; TASK_ID and
# TASK_BASE_REF are in scope from the env cache. Self-gates on
# HOOK_NAME=before_review; best-effort, never fails the hook.
self_heal_changed_files_upload || true

# (W2123) Record the loop state for a successful completion. Self-gates on
# HOOK_NAME=before_review — the hook that fires after /complete succeeds — and
# is best-effort: a failure to record is logged to stderr and swallowed, never
# fatal to the completion.
record_loop_state_for_completion || true

# (D238) THE SINGLE STDOUT WRITER. Claude Code parses a hook's stdout as ONE
# JSON document. run_stride_section emits one object per section, so whenever a
# primary section AND `## after_goal` both ran, stdout carried two concatenated
# documents; a strict parse fails with "Extra data" and the harness falls back to
# treating the whole stream as plain text. Every harness-facing field in it was
# therefore dropped in that configuration — including the
# hookSpecificOutput.additionalContext channel D228 added, which is why D228 had
# to document that channel as best-effort rather than reliable.
#
# jq is NOT a strict parser here and must never be used to verify this: both
# `jq .` and `jq -s` accept a concatenated stream, which is exactly how a D228
# guard test asserted the broken value and passed. Verify with python json.loads.
#
# SHAPE, and why it is conditional. One section ran -> that section's object,
# byte-identical to what shipped before this change; that covers every failure
# path and every route where after_goal does not fire, so no existing consumer
# moves. More than one ran -> a wrapper carrying them in order. The wrapper has
# no "hook" key and the section objects always do, so `if .hook then <single>
# else .sections[] end` discriminates without guessing. The multi-section case
# has no back-compat obligation because what it emitted before parsed for
# nobody.
#
# hookSpecificOutput is HOISTED to the top of the wrapper. It is addressed to the
# harness, not to a section, and the harness only reads the document root — the
# whole point of the fix.
#
# COLLISION RULE: after_goal wins. Only after_goal sets the key today, so this is
# unreachable — but the ordering was originally the other way round, and review
# pointed out it was backwards on the merits: a future primary-section field
# would silently clobber D228's after_goal failure context, which is the one
# payload this whole fix exists to deliver. The clauses below are applied
# primary-first, after_goal-second, so the later one wins. The PowerShell twin
# iterates the sections in order and takes the last, which is the same rule.
emit_hook_stdout() {
  local _primary="$1"
  if [ -z "$_primary" ] && [ -z "$AFTER_GOAL_JSON" ]; then
    return 0
  fi
  if [ -z "$AFTER_GOAL_JSON" ]; then
    printf '%s\n' "$_primary"
    return 0
  fi
  if [ -z "$_primary" ]; then
    printf '%s\n' "$AFTER_GOAL_JSON"
    return 0
  fi
  if [ "${HAS_JQ:-false}" != "true" ]; then
    # DEFENSIVE, and unreachable as the code stands: run_after_goal_section
    # self-gates on HAS_JQ and returns early without it, so AFTER_GOAL_JSON can
    # only be non-empty when jq is present. Kept because the alternative to a
    # merge we cannot perform is emitting a stream nothing can parse, which is
    # the exact defect this function exists to remove — and because a future
    # caller that stashes AFTER_GOAL_JSON without that gate would otherwise
    # reintroduce it silently. Losing the after_goal detail beats losing BOTH
    # objects; the durable per-hook result file (D234) still carries it.
    printf '%s\n' "$_primary"
    return 0
  fi
  jq -n --argjson primary "$_primary" --argjson after_goal "$AFTER_GOAL_JSON" \
    '{sections: [$primary, $after_goal]}
     + (if ($primary.hookSpecificOutput // null) != null
        then {hookSpecificOutput: $primary.hookSpecificOutput} else {} end)
     + (if ($after_goal.hookSpecificOutput // null) != null
        then {hookSpecificOutput: $after_goal.hookSpecificOutput} else {} end)' \
    2>/dev/null || printf '%s\n' "$_primary"
}

# --- Execute the primary hook ---
# run_stride_section emits the structured JSON itself (success or failed shape)
# and finalizes the per-file diff snapshot via the file-scope helper. Failure
# exits 2 here to preserve the existing PreToolUse blocking semantic for
# after_doing (other routes are PostToolUse where exit 2 has no gating effect
# but matches the historical exit shape).
# (D238) Buffered, not printed. A REDIRECT rather than a command substitution:
# `$( )` would run the section in a subshell and discard every global it sets,
# which is the same trap the D228 marker comment warns about.
#
# THE UNREDIRECTED FALLBACK IS NOT OPTIONAL, and review caught its absence as a
# critical regression. Bash does not execute a command at all when it cannot
# open the command's redirect target — so buffering into a file makes running
# the user's hook section conditional on that file being creatable. With
# `.stride/` unwritable (permissions, a full disk, a read-only filesystem) the
# section silently never ran: on the after_doing/PreToolUse route that is the
# quality gate skipped entirely, and since exit 1 does not block in PreToolUse,
# the completion proceeded with tests never having run. Measured against HEAD:
# HEAD exits 0 and runs the section, the buffered version exited 1 and did not.
# The PowerShell twin buffers in memory and its suite asserts this property
# outright (19g, "an unwritable .stride/ does not fail the hook").
#
# So: prefer a private temp file, fall back to the system temp dir, and if no
# buffer can be created anywhere, run the section UNREDIRECTED. Degrading to the
# pre-D238 two-document stdout is strictly better than not running the hook —
# the defect that costs is a parse failure, the one avoided here is a skipped
# quality gate.
# (W3273) A successful claim reports {step: claim, state: finished}, posted in
# the background before the section runs, so a slow `git pull` cannot delay it.
# Only a claim whose own response proved the task identity and carried a claim
# id posts it. Never fatal and never on stdout, which is one JSON document.
if [ "$PHASE" = "post" ] && [ "$HOOK_NAME" = "before_doing" ] \
   && [ "${TASK_IDENTITY_REFRESHED:-0}" = "1" ] && [ -n "${_claim_id:-}" ]; then
  stride_step_post_claim "${TASK_OWNER_ID:-}" "$_claim_id" > /dev/null 2>&1 || :
fi

PRIMARY_JSON_FILE=""
if stride_dir_make; then
  PRIMARY_JSON_FILE=$(mktemp "$PROJECT_DIR/.stride/.primary-section-out.XXXXXX" 2>/dev/null) || PRIMARY_JSON_FILE=""
fi
if [ -z "$PRIMARY_JSON_FILE" ]; then
  PRIMARY_JSON_FILE=$(mktemp "${TMPDIR:-/tmp}/stride-primary-out.XXXXXX" 2>/dev/null) || PRIMARY_JSON_FILE=""
fi
if [ -n "$PRIMARY_JSON_FILE" ]; then
  run_stride_section "$HOOK_NAME" > "$PRIMARY_JSON_FILE"
  PRIMARY_RC=$?
  PRIMARY_JSON=$(cat "$PRIMARY_JSON_FILE" 2>/dev/null || true)
  rm -f "$PRIMARY_JSON_FILE" 2>/dev/null || true
else
  # No buffer anywhere — run it for real. PRIMARY_JSON stays empty, so
  # emit_hook_stdout will not re-print what the section already wrote itself.
  #
  # ANNOUNCE IT. This path gives up the one-document guarantee: if after_goal
  # also runs, stdout carries two concatenated documents again — the pre-D238
  # behaviour, deliberately chosen over not running the user's hook, but a
  # degradation either way. Silence here would leave the rarest state in the
  # script also the least diagnosable, and this script's idiom is the opposite
  # (see AFTER_GOAL UNRESOLVED). Note emit_hook_stdout cannot infer this state:
  # an empty PRIMARY_JSON also means "the section had no commands", which is
  # entirely legitimate, so the notice has to be emitted here where the two are
  # still distinguishable.
  PRIMARY_UNREDIRECTED=true
  echo "stride-hook: could not create a stdout buffer in .stride/ or ${TMPDIR:-/tmp}; the ${HOOK_NAME} section ran unbuffered and stdout may carry two JSON documents" >&2
  run_stride_section "$HOOK_NAME"
  PRIMARY_RC=$?
  PRIMARY_JSON=""
fi

# (D142) Capture TASK_BASE_REF only now — AFTER ## before_doing ran its
# `git pull` / branch checkout — so the base is the post-pull branch point.
# Runs even when the section failed: the claim already succeeded (PostToolUse
# cannot veto it) and a partially-run section still leaves HEAD more accurate
# than the pre-pull value. No-op for every other hook route.
finalize_before_doing

# (W2522) Download the claimed task's attachments only NOW, after the
# ## before_doing section has finished, so a slow download can neither shrink
# that section's budget nor change its blocking result; and whatever the
# section returned, because PostToolUse cannot veto a claim that already
# succeeded. Only a claim whose OWN response proved the task identity
# (TASK_IDENTITY_REFRESHED, D226) downloads, from that claim's data: a
# truncated claim resolves the previous claim's payload from the canonical
# response file and must download nothing, which is why the list is this
# call's own payload (ATTACHMENT_TASK_JSON) and not TASK_JSON. Stdout is discarded because the
# hook's stdout is one structured JSON document; the summary goes to stderr.
if [ "$PHASE" = "post" ] && [ "$HOOK_NAME" = "before_doing" ] \
   && [ "${TASK_IDENTITY_REFRESHED:-0}" = "1" ]; then
  download_task_attachments "${ATTACHMENT_TASK_JSON:-}" > /dev/null || true
fi

# (D511) Stdout is one JSON document, so the warning joins the section's. The
# harness reads that JSON only when the hook exits 0, so a failed section also
# puts the line on stderr, and so does one that already printed its own JSON.
if [ "${CLAIM_WARNING_DUE:-false}" = "true" ]; then
  if [ "${PRIMARY_UNREDIRECTED:-false}" != "true" ]; then
    PRIMARY_JSON=$(add_claim_warning_json "$PRIMARY_JSON")
  fi
  if [ "$PRIMARY_RC" -ne 0 ] || [ "${PRIMARY_UNREDIRECTED:-false}" = "true" ]; then
    printf 'stride-hook: %s\n' "$STRIDE_CLAIM_WARNING" >&2
  fi
fi

if [ "$PRIMARY_RC" -ne 0 ]; then
  # (D238) Failure is always a single-section document — after_goal never runs
  # after a failed primary — so this emits the exact shape that shipped before
  # this change. That matters: exit 2 is the one path whose stdout reaches the
  # model, so it is the shape agents and hook-diagnostician actually read.
  emit_hook_stdout "$PRIMARY_JSON"
  exit "$PRIMARY_RC"
fi

# (W3273) The completion is about to go out and after_doing passed: report
# {step: complete, state: started} and one skipped event per undispatched
# accepted step, read from the payload file only (names, reason codes and
# reasons; never a command or its output). Bounded by the 2-second limit and
# never fatal: whatever the post does, the hook still exits 0 below.
if [ "$PHASE" = "pre" ] && [ "$HOOK_NAME" = "after_doing" ] && [ "$STRIDE_ROUTE_ENDPOINT" = "complete" ]; then
  # _cp_file is the payload file the D484 guard above already resolved.
  stride_step_post_complete "${STRIDE_ROUTE_TASK_ID:-}" "${_cp_file:-}" > /dev/null 2>&1 || :
fi

# --- After-goal routing (W504 / D118 / D119) ---
# When completing the last child of a goal, run the local `## after_goal`
# section as a blocking hook. Detection prefers the handed response when it is
# complete (D118 fast path) and otherwise falls back to a fresh, hook-initiated
# GET /api/tasks/:id/after_goal_status that is immune to harness truncation
# (D119 — the reliability guarantee). route_after_goal keeps the two paths
# mutually exclusive so the section runs at most once. Missing `## after_goal`
# in .stride.md is a clean no-op; the server's grace-window worker still covers
# goal completion when neither path can detect it. A non-zero section exit is
# surfaced via the structured JSON shape, never as a non-zero script exit (the
# primary curl already succeeded).
# (D220) Gate on the endpoint the router already resolved, never on the raw
# command text — a mention of a completion URL is not a completion call.
if [ "$PHASE" = "post" ]; then
  case "$STRIDE_ROUTE_ENDPOINT" in
    complete|mark_reviewed)
      route_after_goal "$RESPONSE_PAYLOAD"
      ;;
  esac
fi

# Clean up env cache and per-file diff snapshot after the final hook in the
# lifecycle. after_goal piggy-backs on after_review's lifecycle when present,
# so this gate intentionally stays on $HOOK_NAME == "after_review".
if [ "$HOOK_NAME" = "after_review" ]; then
  # (W1453) Keep the env cache when after_goal rode this response — the agent
  # still needs GOAL_ID from it for the follow-up
  # PATCH /api/tasks/:goal_id/after_goal. The next claim rewrites the cache.
  if [ "$AFTER_GOAL_ROUTED" != "true" ]; then
    rm -f "$ENV_CACHE" 2>/dev/null || true
  fi
  rm -f "$PROJECT_DIR/.stride-changed-files.json" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-diff-upload-state" 2>/dev/null || true
  rm -f "$PROJECT_DIR/.stride-dirty-baseline" 2>/dev/null || true
fi

# (D238) The one and only stdout write on the success path, after after_goal
# routing has had its chance to contribute a second section.
emit_hook_stdout "$PRIMARY_JSON"

exit 0
