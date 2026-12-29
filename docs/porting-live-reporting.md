# Porting live reporting to the other Stride plugin runtimes

**Audience:** whoever maintains the non-Claude-Code Stride plugin ports (Codex,
Copilot, Gemini, OpenCode, Pi, and any future runtime).
**Status of the reference implementation:** the heartbeat is DONE in the Claude
Code plugin (`stride`), in bash and PowerShell, and so is the session signal
between tasks (sections 13 to 20), the step events (sections 21 to 26) and the
waiting signal (sections 27 and 28).
Later live-reporting parts add their own sections.
Which hooks can tell that the agent is waiting for the user is tested in
[waiting-signal.md](waiting-signal.md).
**Source tasks:** W3188 (the heartbeat on every tool call, the claim id, the
opt-out), W3189 (the 409 stop message, heartbeats between hook commands, this
guide), W3261 (the session signal between tasks), W3273 (the claim, complete
and skipped step events), W3274 (the explorer, planner and reviewer step
events, and the dispatcher's name), W3378 (the waiting signal).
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
  token. Two other paths read it: the Agent-tool path of section 22, only
  `subagent_type` and `tool_use_id`, and the waiting signal of section 27, only
  the four things listed there.

## 4. Where the claim id comes from

The claim response carries `claim_id`, a positive integer. The claim hook
writes it to `.stride-env-cache` as `TASK_CLAIM_ID`, next to `TASK_ID`. An older
server sends no `claim_id`, so no key is written and no heartbeat is sent. A
value that is not a positive integer writes no key. Read the cache the way
`stride_heartbeat_read_cache` does: a line counts only when it starts a record
outside quotes, so a forged `TASK_ID=` line inside a multi-line task description
is ignored, and the last record wins.

A claim command can print other text around the reply, such as a directory
listing before the curl (D511). Parsing the whole output as one JSON document
then loses the id with no error, so:

- Look for the reply inside this call's own output: a top-level JSON object with
  a numeric `data.id` and either a numeric `claim_id` or a `hook` named
  `before_doing`. Keep its own bytes; do not re-serialise it.
- Never take an object from inside a broken or cut-off one, whichever end is
  missing. A task's own text can hold JSON shaped like a claim reply. A nested
  object follows `:`, `,` or `[` with only JSON punctuation back to the last
  string, and is followed by `,`, `]` or `}`; refuse an object with either mark.
- The same reply printed twice is one reply. Two that differ, an error body after
  the reply, or a reply whose `claim_id` is already the cached one, save nothing.
- Never fall back to a response file an earlier call may have written.
- When a claim ends without a saved id, tell the agent in one fixed line that
  quotes no reply text, token or URL. Say nothing for an older server's reply
  with no `claim_id`, or for the server's error body when that comes last. A
  bare task with no `data` around it, or an `error` that is null or empty, is
  neither, and warns. `stride` keeps the text in
  `STRIDE_CLAIM_WARNING`.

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
- **Which event.** The hook does not read stdin for this, so it cannot tell PreToolUse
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

- The heartbeat path does not read stdin (section 3; the one exception, in
  section 27, takes no session id), and the session id arrives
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
- The heartbeat path never takes a session id from stdin: one offered there is
  never used.
- `CLAUDE_SESSION_ID` is used when set; an unsafe id gives no key; a
  subagent's tool call keeps its parent's key.
- Both runtimes of one port send the same signal bytes and write the same key
  file.

The session signal needs a server with `POST /api/agent_sessions/signal`.
Against an older server it logs one 404, so a port can ship before or after the
server.

---

## 21. The step events

While a task is claimed the plugin also reports where the agent is in the
workflow. Step events go to the same route as the heartbeat (section 3), with
the same headers, the same body key order and the same claim id; only the
`events` list differs, and `agent_name` is left out (the heartbeat already
names the agent). Every event object is compact JSON in a fixed key order:
`step`, `state`, then `duration_ms`, `reason_code` and `reason` when present.

| Event | Sent by |
|---|---|
| `{"step":"claim","state":"finished"}` | the claim hook, after a successful claim |
| `{"step":"complete","state":"started"}` | the completion hook, just before the completion goes out |
| `{"step":"explorer","state":"skipped","reason_code":"…","reason":"…"}` | the completion hook, one per `workflow_steps` entry with `dispatched: false` (explorer, planner, implementation or reviewer), after `complete started` in the same request, at most 19 |
| `{"step":"explorer","state":"started"}` | the Agent-tool hook, before a `stride:task-explorer` dispatch runs |
| `{"step":"explorer","state":"finished","duration_ms":1234}` | the Agent-tool hook, after that dispatch returns |
| `{"step":"planner",…}` | the same pair, for a dispatch of the generic `Plan` subagent (the planner of `stride-workflow` Step 3) |
| `{"step":"reviewer",…}` | the same pair, for a `stride:task-reviewer` dispatch |

`state` is `started`, `finished` or `skipped`. A skipped event carries a
`reason_code` only when it is one the server accepts and a `reason`. A
reason over 200 code points ends at its last whole word within them, and is left
out when none fits, since half a token would pass the server's redaction. A started event never carries `duration_ms`. Example body:

```
{"claim_id":777,"events":[{"step":"reviewer","state":"finished","duration_ms":71000}],"client":{"plugin":"stride","version":"1.96.0"}}
```

## 22. The Agent-tool registration

The explorer, planner and reviewer events need a hook on the runtime's
subagent dispatch. In `stride`, `hooks/hooks.json` adds an `Agent` matcher to
`PreToolUse` (`stride-hook.sh agent-step`) and to `PostToolUse`
(`stride-hook.sh agent-step-post`), each with a 5-second timeout, before the
`*` entries. Both always exit 0 and print nothing, so they never block, slow
or change a dispatch.

Of the live-reporting paths, only this one and the waiting signal (section 27)
read the hook's stdin. This one reads exactly two values: `tool_input.subagent_type` and the top-level
`tool_use_id`. **Never read the prompt or the description**: they carry task
text and can carry a token. Extract only the two values with the JSON parser
(bash does it inside `jq`; PowerShell parses the raw input it holds in memory,
then drops it) and check each before any other use, `subagent_type` against `^[A-Za-z0-9:_.-]{1,64}$` and
`tool_use_id` against `^[A-Za-z0-9_-]{1,64}$`; a value that fails is treated as
absent. Without a JSON parser (bash without `jq`), send nothing. The
`tool_use_id` is never sent: it only names local files.

| `subagent_type` | Step |
|---|---|
| `stride:task-explorer` | `explorer` |
| `Plan` | `planner` |
| `stride:task-reviewer` | `reviewer` |
| anything else, or absent | nothing is sent |

The hook fires for a subagent's own tool calls too, so a dispatch made inside a
`stride:task-runner` is reported exactly like one made by the main loop. A
runtime whose subagent dispatch has no hook says so in its README and sends
only the claim and complete events.

## 23. When each step event is sent

- **claim finished:** after the claim response proves a claim id and the env
  cache names the same task and claim, in the background. The claim also
  removes the sent markers and dispatch stamps of every other task and claim.
- **complete started and the skipped events:** in the foreground, once
  `after_doing` has passed and just before the completion request, so it
  arrives while the claim is still held (a task with no review is Done the
  moment the completion succeeds, and a later post would get 409). A completion
  URL with no numeric task id sends nothing.
- **explorer, planner or reviewer started:** on `PreToolUse`, in the
  background. Before posting, write the current Unix time in milliseconds to
  `.stride/.agent-step.<task id>.<claim id>.<step>.<tool_use_id>` (temp file
  and rename).
- **finished:** on `PostToolUse`, in the background. Take the stamp by renaming
  it away (so two hooks never both use it), and send `duration_ms` = now minus
  the stamp, clamped to 0..2147483647. A stamp that is missing, not 1 to 15
  digits, or a symlink gives a finished event with no `duration_ms`. A failed
  dispatch never fires `PostToolUse`; its stamp is removed at the next claim.
- **Once per dispatch:** a sent marker `.stride/.step-sent.<task id>.<claim
  id>.<name>`, created with exclusive create after every gate and before the
  post, stops a second send. Its name is `claim`, `complete`, or for a dispatch
  `<step>-s-<tool_use_id>` and `<step>-f-<tool_use_id>`, so parallel dispatches
  and a second review round each report once. A dispatch with no
  `tool_use_id` uses `_` as its key and makes no marker; two such dispatches
  cannot be told apart, so the last start stamp wins.
- Every gate of sections 4, 7 and 8 applies first: no claim id, a pair that a
  409 stopped or a completion recorded, no auth file, a bad URL or token, or an
  opt-out sends nothing. A failed post is logged as in section 6 and never
  retried.

## 24. The hook outcomes

While the claim is held, the `after_doing` section and the `before_review`
section of a task that waits for review report what they did, on the same
route, headers and body as the other step events. Each request carries one
event, compact JSON in a fixed key order: `step`, `state`, `attempt`, then
`duration_ms`, `reason_code` and `failed_command` when present.

| Event | When |
|---|---|
| `{"step":"after_doing","state":"started","attempt":1}` | before the section's first command |
| `{"step":"after_doing","state":"finished","attempt":1,"duration_ms":1234}` | every command passed |
| `{"step":"after_doing","state":"failed","attempt":1,"duration_ms":1234,"failed_command":"mix test"}` | a command failed; sent before the hook returns the failure |
| `{"step":"after_doing","state":"failed","attempt":1,"duration_ms":1234,"reason_code":"timed_out","failed_command":"mix test"}` | a command ran past the section budget, or the budget ran out before it started |
| the same with `"step":"before_review"` | the `before_review` section of a `needs_review` completion |

- **Which runs report.** `after_doing` reports on the `PreToolUse` of a
  completion whose URL names the cached task, before `complete started`; a URL
  with no numeric task id reports nothing. `before_review` reports on the
  completion's `PostToolUse` only when the response says `needs_review: true`:
  that task waits in Review with its claim still held, so its posts pass the
  `.stride/.heartbeat-completed` gate that stops every other step post. A task
  with no review is Done the moment its completion succeeds and a post would
  only get 409, so its `before_review` reports nothing. An empty section,
  `before_doing`, `after_review` and `after_goal` report nothing.
- **`attempt`** counts runs of that section for this claim, from 1. Take it by
  creating `.stride/.hook-attempt.<task id>.<claim id>.<hook>.<n>` with
  exclusive create for n = 1, 2, … up to 999, after every gate and before
  `started`; the first name you create is the attempt, so two runs racing get
  different numbers. The claim removes the attempt files of every other task
  and claim, so a new claim starts again at 1.
- **`duration_ms`** is the section's own wall clock, the figure its result
  JSON carries, clamped to 0..2147483647.
- **`failed_command`** is the failing command line exactly as `.stride.md`
  holds it. A line over 200 code points keeps its first 200 (a surrogate pair
  is one code point and is never split) back to the end of the last whole word
  in them, a word being a run with no space, tab, CR or LF: when the 201st code
  point is one of those four, all 200 stay; otherwise the word the cut lands
  in is dropped, then any trailing space, tab, CR or LF. So a token that
  straddles the cut is dropped whole rather than sent in part, where the
  server's token-shape redaction could no longer recognise it. With no whole
  word left, leave `failed_command` out. Bash cuts and escapes it with `jq`;
  without `jq` it leaves `failed_command` out of the `failed` event, which the
  PowerShell twin never does, so the byte-for-byte check of Group 88 assumes
  `jq`. **Never send the command's stdout, stderr or any other output**: the
  server redacts token shapes in the command line before storing it, but
  output can hold anything.
- **Foreground, bounded, never fatal.** Every outcome post runs in the
  foreground, so `failed` lands before the agent sees the failure, and the
  foreground step posts of one hook run share one 2-second budget: each post's
  limit is the whole seconds left of it (2 for the first), and once a post
  leaves less than one second, or gets no answer at all (a timeout or a
  refused connection), every later step post of that run is skipped. So a slow
  server that still answers holds a hook for 2 seconds at most, as an
  unreachable one does, not 2 seconds per post. The time is the request's own
  (`curl`'s `%{time_total}`, a stopwatch around the request in PowerShell). A
  `404`, `409` or `5xx` is logged as in section 6. A `409` on a `before_review`
  post stops the pair but leaves no stop notice: the task is complete, so there
  is nothing to stop. Nothing here changes the hook's exit code, stdout or
  result JSON.
- Every gate of section 23 applies first: no claim id, a stopped pair, no auth
  file, a bad URL or token, or an opt-out sends nothing and creates no attempt
  file.

The server checks each event: `attempt` 1 to 2147483647, `failed_command` at
most 200 code points and only on a `failed` event, and `reason_code:
"timed_out"` only on a failed hook step. One refused event refuses the whole
request with a 422, so check each before sending. The skipped events of section
23 still never name a hook step; the section itself reports instead.

`hooks/test-stride-hook.sh` Group 88 and `hooks/test-stride-hook.ps1` Group 56
test this against the stand-in server, and Group 88 compares both scripts'
requests byte for byte apart from `duration_ms`.

## 25. The dispatcher's name

In dispatcher mode the dispatcher passes its own agent name to the runner as
`dispatcher_agent_name` (`docs/task-runner-contract.md`), and the runner claims
and completes as `<dispatcher_agent_name> (stride:task-runner)`, for example
`Claude Opus 5.5 (stride:task-runner)`. The board rolls that name up to the
dispatcher's row, so a task run in a runner shows on the dispatcher's card
rather than as a second agent. With no usable name the runner uses its own name
with the same suffix. The name is display only: it authorizes nothing. A port
with a runner agent carries the same field and the same rule.

## 26. Files a port changes for steps

| Concern | `stride` file |
|---|---|
| The step post, its gates and markers | `hooks/stride-hook.sh` (`stride_step_post`, `stride_step_mark`), `hooks/stride-hook.ps1` (`Invoke-StrideStepPost`, `Send-StrideStepChild`, the `step-send` phase) |
| Claim finished | `stride_step_post_claim` / `Invoke-StrideStepClaim`, from the claim hook |
| Complete started and the skipped events | `stride_step_post_complete`, `stride_step_skipped_events` / `Invoke-StrideStepComplete`, from the completion hook |
| Explorer, planner and reviewer | `stride_agent_step_name`, `stride_agent_step_events`, `stride_agent_step_input`, `stride_agent_step_main` / `Get-StrideAgentStepName`, `New-StrideAgentStepEvent`, `Read-StrideAgentStepInput`, `Invoke-StrideAgentStep`, the `agent-step` and `agent-step-post` phases |
| The Agent-tool registration | `hooks/hooks.json` |
| Hook outcomes | `stride_hook_outcome_start`, `stride_hook_outcome_end`, `stride_hook_outcome_event`, `stride_hook_attempt_next` and `stride_step_gate`, called from `run_stride_section` / `Start-StrideHookOutcome`, `Complete-StrideHookOutcome`, `New-StrideHookOutcomeEvent`, `New-StrideHookAttempt` and `Get-StrideStepPair`, called from `Invoke-StrideSection` |
| The dispatcher's name | `docs/task-runner-contract.md`, `agents/task-runner.md`, `skills/stride-workflow/optional-dispatcher-mode.md` |
| Tests | `hooks/test-stride-hook.sh` Groups 86, 87 and 88, `hooks/test-stride-hook.ps1` Groups 54, 55 and 56 |
| User docs and release | `README.md`, `SECURITY.md`, `CHANGELOG.md`, `.claude-plugin/plugin.json` |

Tests to add in each runtime, against the same stand-in server: each of the
three dispatch types sends started and then finished with a `duration_ms`;
other types, no type and no claim send nothing; a prompt holding a token is
never sent or stored; parallel dispatches each report once; the hook fires for
a call made inside a runner; a hanging server never holds the dispatch; and
both runtimes of one port send the same bytes. The step events need a server
with the activity route's step support; against an older server they are
refused or logged like any other failed post, never fatal.

## 27. The waiting signal

While a task is claimed, the plugin tells the server when the agent waits for
the user, on the activity route of section 3 and under its headers and limits:

```json
{"claim_id":777,"events":[{"step":"user_wait","state":"started","kind":"permission"}],"client":{…}}
{"claim_id":777,"events":[{"step":"user_wait","state":"finished"}],"client":{…}}
```

`kind` is `permission` or `question`, on a start only. `agent_name` is left out,
as for the step events (section 21). The server ignores any other field of the
event. A second start is allowed and replaces the kind.

**Which events.** `stride` starts on `PermissionRequest`; a question is one
whose tool is `AskUserQuestion`. It ends on the first of these, which
[waiting-signal.md](waiting-signal.md) tested:

| Event | Ends the wait of |
|---|---|
| `PostToolBatch` | The same agent |
| `SubagentStop` | That subagent; one with no `agent_id` ends nothing |
| `Interrupt`, `UserPromptSubmit`, `Stop` | The same agent, in practice the main one |
| `Stop` of the main agent | Also every subagent whose id is not in `background_tasks`. With no such list, none |
| `SessionEnd` | Every agent |

**The end of a turn (W3405).** An agent that ends its turn while it holds a task
goes on only when the user writes, so that is a wait of kind `question` too.
`Stop` runs a phase of its own, `user-wait-stop`. It ends the prompts as in the
table, then records the turn's wait when all of these hold:

- the event is the main agent's `Stop`;
- `background_tasks` is a list with no `running` entry. An entry without a status
  counts as running, and with no list there is no wait;
- `session_crons` is absent or empty.

The start is sent **15 seconds later**, and only when the record is still there
and the Stop gate's counter, `.stop-gate-blocks`, still has the first line it had
at the `Stop` or none: a new count means that the gate refused the stop. A new
`Stop` in that time starts the 15 seconds again. A `Stop` during the wait leaves
it as it is, unless something now runs, which ends it.

| Event of the main agent | What it does to the turn's wait |
|---|---|
| `UserPromptSubmit`, `Interrupt`, `PostToolBatch`, `SessionEnd` | Ends it |
| `PreToolUse` | Ends it, and never a prompt's wait. The `heartbeat` phase does this after its post, and reads the hook input only while a turn's record exists |

An event with an `agent_id` never ends it. `STRIDE_TURN_WAIT_SECS` shortens the
delay for the tests, from 1 to 15; any other value means 15. Do not decide on the
last message, `stop_hook_active` or a tool's flag. A port needs its runtime's own
answer to "is the agent still at work in the background"; without one it does not
send this wait. The trials behind this are in
[When the turn ends while a task is held](waiting-signal.md#when-the-turn-ends-while-a-task-is-held).

`PostToolUse` is left out on purpose. A tool call that needed no permission runs
and reports while the same agent's prompt is still open, so it would end the
wait too early. Telling the two apart needs the tool input, which this path must
not read. A port must first find out which events its own runtime has, and must
never guess a start: a runtime with no such event does not send the signal.

**One start and one end.** Any number of agents can have a prompt open, so the
hook does not post by itself. It keeps small one-line files under `.stride/`,
where T is the task id and C the claim id:

| File | Meaning |
|---|---|
| `.user-wait.T.C.<agent>` | That agent has a prompt open; holds the kind. `<agent>` is `main` or `sub-<agent_id>` |
| `.user-wait.T.C.turn` | The main agent's turn ended; holds the time of the `Stop` and the gate's counter line at that moment. Counts as a `question` once it is 15 seconds old |
| `.user-wait-on.T.C` | The kind the server was told; no file means no wait |
| `.user-wait-lock.T.C` | Held by one worker while it compares and posts |
| `.user-wait-refused.T.C` | An older server refused the signal; send no more for this claim |

The hook changes its own agent's file and starts a background worker. The worker
takes the lock, works out what is open now (`question` if any agent has one,
else `permission`, else nothing) and compares that with `.user-wait-on`. If they
differ, it posts once, so a change of the kind during a wait sends a new start. So prompts opened together send one start, only the last
answer sends the end, and an end never overtakes its start. The rules:

- **A start waits one second** before it is compared, so a prompt answered at
  once by another hook is not shown. An end does not wait.
- **Write `.user-wait-on` before posting a start.** A start that got no answer
  may still have arrived, so its end must be sent. Do not send a lost start again.
- **Keep it when an end gets no answer, a `429` or a `5xx`**, and try again at
  the next ending event. Delete it after any other answer.
- **The lock** is an exclusive create that holds an owner token. An owner that
  has not changed for 5 seconds is dead, since a post takes at most 2; take its
  lock. Give up after 30 seconds. Remove the lock only when it is still yours.
- **A `404` or a `422`** on this event means an older server. Write
  `.user-wait-refused`, delete the wait files, and send no more for this claim.
  It must never write `.heartbeat-stopped`: the heartbeats go on. A `409` does,
  exactly as in section 7.
- **Every gate of section 23 applies**: no claim, a stopped or completed pair, no
  auth file, or an opt-out sends nothing. An ending event then also deletes the
  wait files.
- **A completion** deletes the wait files after it writes
  `.heartbeat-completed`, and sends no end: the server ends the wait itself. A
  claim deletes the wait files of every other task and claim.

**What it may read.** The event name, whether the tool is the question tool, the
agent id, the background tasks' ids and status, and whether a scheduled prompt
exists. Check the event name and the agent id
against a fixed charset (`[A-Za-z0-9_-]`, 1 to 64 characters for an id). An agent
id outside it makes the event a no-op, because the id becomes part of a file
name. The background tasks' ids are only compared with ids already recorded. The input also holds
the command or question being asked; never copy that to a variable, a file, the
log or the request.

**It must not touch the prompt.** Print nothing and exit 0 whatever happens:
output on these events can answer the prompt or block the stop. The hook only
writes files and starts the worker, so a slow server never holds it.

## 28. Files a port changes for the waiting signal

| Concern | `stride` file |
|---|---|
| The registration | `hooks/hooks.json`: `PermissionRequest`, `PostToolBatch`, `SubagentStop`, `Interrupt`, `UserPromptSubmit`, `Stop` (`user-wait-stop`), `SessionEnd`, 5-second timeout, no matcher; `PreToolUse` through the `heartbeat` entry |
| The hook, its input and the worker | `stride_user_wait_main`, `stride_user_wait_input`, `stride_user_wait_sync` in `hooks/stride-hook.sh` / `Invoke-StrideUserWait`, `Read-StrideUserWaitInput`, `Sync-StrideUserWait` in `hooks/stride-hook.ps1`; the `user-wait`, `user-wait-end`, `user-wait-stop` and (PowerShell) `user-wait-sync` phases |
| The turn's wait | `stride_turn_wait_secs`, `stride_turn_wait_counts` / `Get-StrideTurnWaitSecs`, `Test-StrideTurnWaitCounts`; the `stop` and `resume` modes of the hook function |
| Clearing at a claim and a completion | `stride_step_post_claim`, `record_completed_claim` / `Invoke-StrideStepClaim`, `Write-CompletedClaim` |
| Tests | `hooks/test-stride-hook.sh` Group 91, `hooks/test-stride-hook.ps1` Group 57 |
| User docs and release | `README.md`, `SECURITY.md`, `CHANGELOG.md`, `.claude-plugin/plugin.json` |

Tests to add in each runtime, against the same stand-in server: a permission
prompt and a question each send a start and an end; two open prompts send one of
each, also when they open at the same moment; a no ends the wait at the agent's
next event; another agent's tool call does not end it; a hanging server never
holds the hook; no claim, a completed task and each opt-out send nothing; a `404`
and a `422` stop the signal and not the heartbeat; broken input sends nothing;
no sentinel from the prompt reaches a request or a file; and both runtimes of
one port send the same bytes. For the turn's wait: a `Stop` with nothing running
sends one start after the delay; something running, a scheduled prompt, a missing
list or a refused stop sends none; two stops send one start; each ending event
ends it, a helper's never does; and a prompt open at the same time is one wait
with it.
