# Porting live reporting to the other Stride plugin runtimes

**Audience:** whoever maintains the non-Claude-Code Stride plugin ports (Codex,
Copilot, Gemini, OpenCode, Pi, and any future runtime).
**Status of the reference implementation:** the heartbeat is DONE in the Claude
Code plugin (`stride`), in bash and PowerShell. This guide covers the heartbeat
only; later live-reporting parts add their own sections.
**Source tasks:** W3188 (the heartbeat on every tool call, the claim id, the
opt-out), W3189 (the 409 stop message, heartbeats between hook commands, this
guide).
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
  sends nothing.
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
