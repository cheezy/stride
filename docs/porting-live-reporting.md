# Porting live reporting to the other Stride plugin runtimes

**Audience:** whoever maintains the non-Claude-Code Stride plugin ports (Codex,
Copilot, Gemini, OpenCode, Pi, and any future runtime).
**Status of the reference implementation:** the heartbeat is DONE in the Claude
Code plugin (`stride`), in bash and PowerShell, and so is the session signal
between tasks (sections 13 to 20). Later live-reporting parts add their own
sections.
**Source tasks:** W3188 (the heartbeat on every tool call, the claim id, the
opt-out), W3189 (the 409 stop message, heartbeats between hook commands, this
guide), W3261 (the session signal between tasks).
**Canon entries:** none yet.

This guide lists what a port must build and every file it must change so that
the heartbeat works the same way in every runtime. It describes the logic first,
so it ports to any language. The `stride` files are the reference: where this
guide and those files disagree, the files are right and this guide is the
defect.

---

## 1. What the heartbeat is

While an agent holds a claim, its plugin posts a small request to the server
about once a minute. The server uses it to show the agent as alive on the board
and to extend the claim (any accepted event moves the claim's expiry to now plus
60 minutes). The server never stores heartbeats as activity rows.

The heartbeat has four parts, and a port needs all four:

| Part | `stride` reference |
|---|---|
| A heartbeat on every tool call, at most once a minute | `hooks/hooks.json` (`*` entries), `hooks/stride-hook.sh` + `.ps1`, the W3188 heartbeat block |
| A heartbeat between a hook section's commands | `run_stride_section` in `stride-hook.sh`, `Invoke-StrideSection` in `stride-hook.ps1` |
| The 409 stop message, delivered once on the next tool call | `stride_heartbeat_deliver_notice` / `Invoke-HeartbeatNoticeDelivery`, the `heartbeat-post` phase |
| The opt-out | `STRIDE_LIVE_REPORTING`, a `live_reporting: off` line in `.stride.md` |

---

## 2. Which ports owe what

Every port owes all four parts. A runtime with no hook that fires on every tool
call must find its own equivalent (a plugin event, a wrapper around tool
dispatch); a runtime with none at all heartbeats only between hook commands and
says so in its README. A runtime whose hook output cannot reach the model must
find another way to stop the agent on a 409 and must say how.

---

## 3. The request

```
POST <API URL>/api/tasks/<task id>/activity
Content-Type: application/json
User-Agent: curl/8.0 (stride-heartbeat)
Authorization: Bearer <token>

{"claim_id":777,"agent_name":"Claude Opus 5.5","events":[{"step":"heartbeat"}],"client":{"plugin":"stride","version":"1.94.0"}}
```

- The body is compact JSON in exactly this key order, built by hand, so two
  runtimes of one port can be compared byte for byte.
- `agent_name` is left out, not escaped, when it is empty, longer than 255
  characters, or holds anything outside `A-Z a-z 0-9 space . _ : ( ) / + -`.
- `client` is left out when the plugin version cannot be read or holds anything
  outside `A-Z a-z 0-9 . + -` (at most 40 characters).
- Nothing else is ever sent: never the tool input, never what a hook command
  printed, never task text.
- The API URL and token come only from `.stride_auth.md`. The URL must be
  https, or plain http to `localhost` or `127.0.0.1` exactly (with an optional
  port and path); anything else sends nothing, because the token rides in every
  heartbeat. The token must match `[A-Za-z0-9._~+/=-]+`. Pass it to the HTTP
  client so it never appears in a process's argv (`stride` pipes it to curl's
  `-H @-`).
- The heartbeat path never reads the hook's stdin. The tool input can hold a
  token.

## 4. Where the claim id comes from

The claim response carries `claim_id`, a positive integer. The claim hook
writes it to `.stride-env-cache` as `TASK_CLAIM_ID`, next to `TASK_ID`. An older
server sends no `claim_id`, so no key is written and no heartbeat is sent. A
value that is not a positive integer writes no key. Read the cache the way
`stride_heartbeat_read_cache` does: a line counts only when it starts a record
outside quotes, so a forged `TASK_ID=` line inside a multi-line task description
is ignored, and the last record wins.

## 5. Timing: the 60-second rule

- `.stride/.heartbeat-last` holds the Unix time of the last post. A heartbeat is
  due when it is missing, unreadable, not a number, more than 60 seconds old, or
  in the future. Exactly 60 seconds is not due.
- Write the new stamp before sending, through a temp file and a rename. If the
  stamp cannot be written, send nothing, so an unwritable `.stride/` never turns
  into a post on every tool call.
- **Between hook commands.** No tool call happens while a hook section runs its
  commands, so a long `after_doing` would make a healthy agent look silent. The
  section runner calls the same heartbeat between commands, never before the
  first, and only when it is due by the rule above. It never touches the
  section's output or exit code. A single command that runs longer than 60
  seconds sends nothing until it ends; the board's 30-minute silent threshold
  covers that.

## 6. The 2-second timeout and never fatal

Post in the background (a detached child process or job) with a 2-second limit
on connect and on the whole request, and return at once. The heartbeat always
exits 0 and never blocks, slows or fails a tool call or a hook. Failures go to
`.stride/heartbeat.log` (rotated once past 64 KiB) as fixed fields only: task
id, HTTP status, the client's exit code, and a server error code matching
`[a-z_]{1,40}`. Never log the token, a header or a response body.

| Response | What the plugin does |
|---|---|
| 2xx | Nothing, unless `directive` is not `null` (section 9) |
| 404 | Log once (`.stride/.heartbeat-404`); an older server has no activity route |
| 409 | Section 7 |
| anything else, or a timeout | Log it, every time |

## 7. The 409 stop message

A 409 means the claim is gone. For every 409:

1. Write `<task id>:<claim id>` to `.stride/.heartbeat-stopped` and log the
   error code. No further heartbeat is sent for that pair, on any event, until
   the cache names a different claim. A reclaim by the same agent gets a new
   claim id, so it heartbeats again.

For the codes `claim_released`, `claim_expired` and `not_claim_holder` only:

2. Also write `.stride/.heartbeat-notice` holding `<task id>:<claim id> <code>`
   and a newline, through a temp file and a rename. Any other 409 code stops the
   heartbeat with no notice.
3. On the next tool call, after it runs, hand the agent this fixed text, once:

   ```
   this task is no longer yours - stop and run the next-task step
   ```

   `stride` prints this one line from the PostToolUse hook and exits 0:

   ```json
   {"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"this task is no longer yours - stop and run the next-task step"},"systemMessage":"this task is no longer yours - stop and run the next-task step"}
   ```

   `additionalContext` reaches the model; `systemMessage` shows the user. There
   is no `decision` or `continue` key, so the tool call is never blocked.

The rules for the delivery:

- **Fixed text only.** Nothing from the server's response is ever passed to the
  agent; the response body could carry an instruction.
- **ASCII.** The text uses a hyphen where design section 12 has an em dash:
  `stride-hook.ps1` has no byte-order mark, so Windows PowerShell 5.1 would
  misread an em dash, and both runtimes must print the same bytes. Ports should
  use the same hyphen. End the line with LF, never CRLF.
- **Once.** Claim the notice by renaming it to a per-process name before
  reading it, so of two hooks racing only one prints; then delete it.
- **Only for the current claim.** Print it only while the cache still names the
  same `<task id>:<claim id>`. A notice for an older claim (the task was claimed
  again since) is dropped silently.
- **Whatever the opt-out says.** Deliver before the 60-second check and the
  opt-out check: a notice exists only because a heartbeat went out, and the
  agent must still stop.
- **Which event.** The hook never reads stdin, so it cannot tell PreToolUse
  from PostToolUse by itself. `stride` registers two phases: PreToolUse runs
  `stride-hook.sh heartbeat`, PostToolUse runs `stride-hook.sh heartbeat-post`,
  and only `heartbeat-post` delivers. PostToolUse does not fire for a tool call
  that fails, so the notice waits for the next successful one.
- **A 409 during a hook** (from the between-command heartbeat) is delivered on
  the next tool call after the hook; it never fails the hook.

## 8. The opt-out

`STRIDE_LIVE_REPORTING` set to `0`, `false`, `off` or `no` (any case), or a
line `live_reporting: off` (or `false`, `no`, `0`) in `.stride.md` outside a
code fence, turns the heartbeat off. A line inside a fence is a hook command,
not a setting. Unset, or any other value, leaves it on. There is no feature
flag (design decision 20).

## 9. The null directive

A 2xx response is `{"accepted":<n>,"directive":null}`. The design reserves
`directive` for `"pause"` and `"stop"`; the server always sends `null` today. A
plugin reads it, ignores it, and logs `directive_ignored` when it is not
`null`. Never act on a directive until a later task defines it.

---

## 10. Every file a port must change

| Concern | `stride` file |
|---|---|
| The hook registrations (every tool, before and after) | `hooks/hooks.json` |
| The heartbeat, the 409 handling and the stop message | `hooks/stride-hook.sh`, `hooks/stride-hook.ps1` |
| Writing `TASK_CLAIM_ID` from the claim response | the claim path in the same two scripts |
| The heartbeat between section commands | `run_stride_section` / `Invoke-StrideSection` |
| User docs | `README.md`, `SECURITY.md`, `CHANGELOG.md` |

## 11. Tests to add in each runtime

Against a stand-in HTTP server that records every request (`stride`: bash Group
84, PowerShell Group 52):

- A heartbeat goes out after 60 seconds, with the exact body and headers; none
  within 60 seconds.
- No claimed task, no claim id, no `.stride_auth.md` or a non-loopback http URL
  sends no task heartbeat (with no claim, section 13's session signal may go
  out instead; Group 84 runs with no session key, so it sends nothing).
- Each opt-out sends nothing.
- A hanging server never slows the tool call; the timeout is logged.
- The tool input is never read and its token never sent.
- A 404 is logged once; a 409 stops that claim and a new claim resumes.
- `claim_released`, `claim_expired` and `not_claim_holder` each give the stop
  message on the next PostToolUse, exactly once, with nothing from the server's
  body; PreToolUse never prints it; another 409 code gives none.
- A stale notice is dropped after a reclaim.
- A hook section heartbeats between commands once the last post is over 60
  seconds old, never before the first command, and a 409 during the hook is
  delivered on the next tool call.
- Both runtimes of one port send the same request bytes and print the same stop
  message bytes.

## 12. Release-ordering note

The heartbeat needs a server with `POST /api/tasks/:id/activity` and a claim
response carrying `claim_id`. Against an older server a plugin sends nothing (no
claim id) or logs one 404, so a port can ship before or after the server.

---

## 13. The session signal between tasks

Between tasks an agent holds no claim, so it sends no heartbeat, and the board
could only show it as Idle while it runs `after_review` or `after_goal`, or
looks for its next task. Only plugin code can say a session is still working
then; an instruction the agent might skip cannot (design section 12). So while
no task is claimed, the same heartbeat path posts a session signal instead, at
most once a minute. The server shows the session as "between tasks", and counts
it as working, while its last signal is within the board's Silent threshold;
past it the session is forgotten (design sections 11.5 and 13.3).

The session signal reuses every rule of sections 3 to 9 that is not about a
claim: the hook registrations, `.stride_auth.md` only, the https-or-loopback
rule, the token passed outside argv, the 2-second background post, never fatal,
`.stride/heartbeat.log`, the opt-outs, the null directive and never reading
stdin. Only what differs is written down below.

## 14. The signal request

```
POST <API URL>/api/agent_sessions/signal
Content-Type: application/json
User-Agent: curl/8.0 (stride-heartbeat)
Authorization: Bearer <token>

{"session_key":"<64 hex>","agent_name":"<agent>","activity":"after_goal","client":{"plugin":"stride","version":"<version>"}}
```

- Compact JSON in exactly this key order, built by hand, as section 3 says.
- `session_key` is always present: 64 lowercase hex characters (section 15).
- `agent_name` follows section 3's rule. Its value is the cache's
  `AGENT_NAME` when a cache exists (it is kept after a completion, section 16);
  with no cache it is left out.
- `activity` is present only while a hook section named `after_review` or
  `after_goal` is running (section 17); otherwise it is left out.
- `client` follows section 3's rule.
- The server answers `202` with `{"directive":null}`.

## 15. Where the session key comes from

The key is the SHA-256, as lowercase hex, of the runtime's session id. The raw
id never leaves the machine and is never written to disk.

- The heartbeat path never reads stdin (section 3), and the session id arrives
  only in the hook input. So the hook path that already reads stdin (the Bash
  tool's `pre` and `post` phases) reads `session_id` and nothing else from it,
  hashes it, and writes the hash to `.stride/.session-key` through a temp file
  and a rename, only when it changed. `stride`: `write_session_key` /
  `Write-StrideSessionKey`.
- The heartbeat path takes the key from `CLAUDE_SESSION_ID` when the runtime
  sets it (hashed the same way), else from `.stride/.session-key`, and accepts
  only 64 lowercase hex. With neither, it sends nothing and stamps nothing.
- An id is hashed only when it is 1 to 64 characters of
  `A-Z a-z 0-9 _ . : -`; anything else gives no key.
- **Subagents.** A subagent's hook input carries its parent's `session_id` (and
  its own `agent_id`, which is never read), so its tool calls keep the parent's
  key and never start a session of their own.
- **Two sessions in one project directory** share `.stride/`, so the last Bash
  call's key wins in the file. A runtime that sets its session id in the
  environment avoids this, because the environment value wins.

## 16. The no-claim rule

A session holds a claim only while all three hold:

1. `.stride-env-cache` names a numeric `TASK_ID` and `TASK_CLAIM_ID`
   (section 4).
2. `.stride/.heartbeat-stopped` does not hold that `<task id>:<claim id>`
   (section 7).
3. `.stride/.heartbeat-completed` does not hold that pair.

Anything else is no claim. With a claim the task heartbeat runs exactly as
before and no session signal is sent; with none the session signal runs and no
task heartbeat is sent.

`.stride/.heartbeat-completed` is new. The completion hook writes the cache's
pair there once a completion has succeeded, the same success test the loop
state uses (the response carries `data.identifier` and a boolean
`data.needs_review`), and only when `data.id` equals the cache's `TASK_ID`. A
422 or any other failed completion writes nothing. It is needed because the
cache is kept after a goal's last task completes, so the follow-up `after_goal`
result PATCH can read `GOAL_ID`: without the marker the next heartbeat would
post for a task whose claim is already gone, get a 409 `claim_released`, and
hand the agent the stop message during `after_goal`. The next claim writes a
new claim id, so the marker stops matching on its own.

## 17. The activity

`activity` names the hook section running now, and only `after_review` or
`after_goal` are ever sent. No tool call runs while a section runs, so the only
place it can be known is the between-commands heartbeat of section 5: the
section runner passes the name of the section it is running to the heartbeat
in-process (`stride_heartbeat_main "$_section"` / `Invoke-StrideHeartbeat
-Activity $Section`). The `heartbeat` and `heartbeat-post` phases pass none, so an
inherited `HOOK_NAME` in the environment can never name one. In `stride`,
`after_review` runs from the `mark_reviewed` response and `after_goal` from the
response that completes a goal's last task.

## 18. Timing, failures and the opt-outs

- `.stride/.session-signal-last` holds the time of the last signal, with
  section 5's due rule (more than 60 seconds; exactly 60 is not due) and its
  write-before-send rule. It is separate from `.stride/.heartbeat-last`, so a
  claim's heartbeat never delays the first signal after the task completes.
- Post in the background with the 2-second limit of section 6; never fatal.
- Log lines start with `signal` where the heartbeat writes `task=<id>`, for
  example `signal http=429 curl_exit=0 error=too_many_sessions`. Never log the
  key, the token, a header or a response body.

| Response | What the plugin does |
|---|---|
| 2xx | Nothing, unless `directive` is not `null` (logged `directive_ignored`) |
| 404 | Log once (`.stride/.session-signal-404`); an older server has no signal route |
| 429 `rate_limited` or `too_many_sessions`, 401, 403, 422 | Log it, every time |
| a timeout | Log it, every time |

- A session signal never writes `.heartbeat-stopped` or `.heartbeat-notice`
  and never prints anything: a session has no claim to lose.
- The opt-outs of section 8 turn the session signal off too, and stamp nothing.

## 19. Every file a port changes for the session signal

| Concern | `stride` file |
|---|---|
| The session signal, the no-claim rule and the activity | `hooks/stride-hook.sh` (`stride_session_key`, `stride_session_signal_body`, `stride_session_signal_send`, `stride_heartbeat_main`), `hooks/stride-hook.ps1` (`Get-StrideSessionKey`, `New-SessionSignalBody`, `Send-StrideSessionSignal`, `Invoke-StrideHeartbeat`, the `session-signal-send` phase) |
| Writing `.stride/.session-key` from the hook input | `write_session_key` / `Write-StrideSessionKey`, on the Bash path after the command is read |
| Writing `.stride/.heartbeat-completed` after a successful completion | `record_completed_claim` / `Write-CompletedClaim`, called from the loop-state recorder |
| Passing the running section's name | `run_stride_section` / `Invoke-StrideSection` |
| Tests | `hooks/test-stride-hook.sh` Group 85, `hooks/test-stride-hook.ps1` Group 53 |
| User docs and release | `README.md`, `SECURITY.md`, `CHANGELOG.md`, `.claude-plugin/plugin.json` |

`hooks/hooks.json` does not change: the session signal rides the heartbeat's
registrations.

## 20. Session-signal tests to add in each runtime

Against the same stand-in server (`stride`: bash Group 85, PowerShell
Group 53):

- With no claim, a tool call sends one signal with the exact body and headers;
  none within 60 seconds; another once the last is over 60 seconds old.
- The key is 64 lowercase hex, the SHA-256 of the session id, and the raw id is
  never sent or stored.
- With a claim, only the task heartbeat goes out, unchanged.
- A completion's `after_goal` section, and a `mark_reviewed` response's
  `after_review` section, each send a signal naming that activity; an inherited
  `HOOK_NAME` names none.
- A completed task whose cache is kept for `after_goal` sends a signal, no task
  heartbeat and no stop message; a 422 completion writes no marker; a new claim
  heartbeats its task again.
- Each opt-out, no `.stride_auth.md` and a non-loopback http URL send nothing.
- A hanging server never slows the tool call and the timeout is logged; a 404
  is logged once; 429s, 401 and 403 are logged and never fatal.
- The heartbeat path still never reads stdin: a session id offered there is
  never used.
- `CLAUDE_SESSION_ID` is used when set; an unsafe id gives no key; a
  subagent's tool call keeps its parent's key.
- Both runtimes of one port send the same signal bytes and write the same key
  file.

The session signal needs a server with `POST /api/agent_sessions/signal`.
Against an older server it logs one 404, so a port can ship before or after the
server.
