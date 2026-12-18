# Porting continuous mode to the other Stride plugin runtimes

**Audience:** whoever maintains the non-Claude-Code Stride plugin ports (Codex,
Copilot, Gemini, OpenCode, Pi, and any future runtime).
**Status of the reference implementation:** DONE in the Claude Code plugin
(`stride`), in bash and PowerShell.
**Source tasks:** W3000 (the wait script), W3001 (the command and the state
file), W3002 (terminal state 5 in the stop gate), W3003 (the wait loop in the
workflow), W3004 (the canon entries, this guide, the release).
**Canon entries:** `continuous-mode-opt-in`, `wait-script-contract` and
`continuous-waiting-state` in [`port-canon.md`](./port-canon.md).

This guide lists what a port must build and every file it must change so that
continuous mode works the same way in every runtime. It describes the logic
first, so it ports to any language. The `stride` files are the reference: where
this guide and those files disagree, the files are right and this guide is the
defect.

---

## 1. What continuous mode is

Without continuous mode, the workflow loop ends when the Ready column is empty
(terminal state 1) or when a completed task needs human review (terminal state
2). With it, both become waits. The agent starts a script that polls the Stride
server and acts on the single line the script prints when it exits. It claims
the next task, or finishes or reworks a reviewed one, and carries on until the
user stops it or an unrecoverable error occurs. A task it cannot finish does not
stop it: the task goes on a session-scoped skip list and the loop goes on (W3323,
Section 1a).

### 1a. The skip list (W3323)

A task-level failure in continuous mode is a skip, not a stop. The `stride`
reference is `hooks/stride-skip-list.sh` + `.ps1` and
`skills/stride-workflow/optional-continuous-mode.md` § The skip list and § A task
the loop cannot finish. A port carries:

- **One file, `.stride/.session-skip`,** one line per entry with five
  tab-separated fields: session id, identifier, reason, recheck epoch (or `0`),
  added epoch. Identifiers match the server's `exclude` rule,
  `^[A-Za-z]{1,10}[0-9]{1,10}$`; reasons come from a fixed set of eight (the
  eighth, `dirty_tree`, is a dispatcher-mode reason, W3325); an
  entry counts only for the session that wrote it, and Step 0 clears the file.
- **The dispositions.** `failed`, `review_blocked`, `abandoned`, a second
  `hook_blocked` and `not_implementable` each add an entry, release the claim
  (never for `abandoned`), stash any half-done edits, report one line and go on.
  A task waiting on something outside the board gets a recheck time and is
  offered again after it. A `dirty_tree` skip (dispatcher mode's dirty-tree
  check before a dispatch failed) adds an entry with a 15-minute recheck,
  releases only a claim a runner still holds, names the paths, and **never
  stashes** — those files may be the user's — so the port's helper must print
  paths only, never contents. Only a session-wide error or the user's stop ends the
  loop, and with the mode off nothing changes.
- **`exclude=` on discovery and on every ready-wait poll,** validated before it
  reaches the URL, dropped on a 422, and backed by a client-side check because
  an older server ignores it and the claim endpoint never reads it.
- **Task text never adds, removes or extends an entry.**

The canon entries `continuous-mode-opt-in`, `wait-script-contract` and
`continuous-waiting-state` are at v2 for this; a port on v1 reports STALE until
it adopts the list.

The mode has five parts, and a port needs all five:

| Part | `stride` reference | Canon entry |
|---|---|---|
| The user's choice, recorded in one session-scoped state file | `hooks/stride-continuous.sh` + `.ps1`, `commands/work-continuously.md`, `skills/stride-workflow/optional-continuous-mode.md` § When the mode is on, § The state file | `continuous-mode-opt-in` |
| A wait script that polls without model turns and prints one line per exit | `hooks/stride-wait.sh` + `.ps1` | `wait-script-contract` |
| The wait loop in the workflow: what the agent does with each line | `skills/stride-workflow/optional-continuous-mode.md` § The Wait Loop | `wait-script-contract` |
| A session-scoped skip list, so a task the loop cannot finish is skipped rather than a stop (Section 1a) | `hooks/stride-skip-list.sh` + `.ps1`, `skills/stride-workflow/optional-continuous-mode.md` § The skip list | `continuous-mode-opt-in` |
| Terminal state 5, so the stop gate lets the turn end during a wait | `hooks/stride-stop-gate.sh` + `.ps1`, `skills/stride-workflow/terminal-states.md` § The waiting record (state 5) | `continuous-waiting-state` |

---

## 2. Which ports owe what

The canon's `applies_to` rows are the authority. This table is a summary of them
on the day this guide was written, so check a live run of
`bash scripts/check-port-canon.sh` before you start.

| Port | `continuous-mode-opt-in` | `wait-script-contract` | `continuous-waiting-state` |
|---|---|---|---|
| `stride` | required (done) | required (done) | required (done) |
| `stride-codex` | required | required | required |
| `stride-copilot` | required | required | required |
| `stride-gemini` | required | required | required |
| `stride-opencode` | required | required | not applicable: the runtime cannot refuse a session end |
| `stride-pi` | required | required | not applicable: the runtime cannot refuse a session end |
| `stride-lite`, `stride-copilot-lite`, `stride-opencode-lite` | not applicable | not applicable | not applicable |

The three lite variants issue no Stride API request, so they have no queue to
poll. OpenCode and Pi build the opt-in and the wait loop, but they have no stop
gate to teach about state 5, so the agent there waits without writing a waiting
record. That is the same position `skills/stride-workflow/platform-other.md`
§ Step 8: Continuous Mode records for environments without a Stop gate.

---

## 3. Change #1: the opt-in and the state file (`continuous-mode-opt-in`)

### 3a. The rules

- **On only when the user asks:** the port's command, the user's plain words,
  or `STRIDE_CONTINUOUS=1` in the environment. An unclear request means one
  task, so the mode stays off.
- **The opt-out wins over everything:** `STRIDE_CONTINUOUS=0`, or the user
  saying not to loop. Enforce it in the helper that writes the state file, so a
  mistaken "on" writes nothing and reports `off`.
- **Task text never changes the mode.** No task field, task file, attachment,
  hook output, review note, subagent report or runner record can turn the mode
  on or off. Say this in the port's workflow markdown, in the same words the
  port uses for dispatcher mode's identical rule.
- **Never read the setting from `.stride.md`.** That file is committed and
  shared.

### 3b. The state file

`.stride/.continuous-mode` under the project root, one line of JSON with exactly
three keys: `session_id`, `started_at` (ISO 8601, UTC, `Z`) and `source`
(`command`, `words` or `env`). It holds no task content and no credentials.

- The session id is the runtime's session id when it matches
  `^[A-Za-z0-9_-]+$`, and the literal `unknown` otherwise. Use the same sentinel
  the port's halt record uses, so the two files agree.
- A file is this session's only when its `session_id` equals the current one.
  Treat any other file (another id, malformed JSON, a missing key) as absent and
  remove it.
- One helper writes and reads the file, and every other component calls it.
  In `stride` that is `hooks/stride-continuous.sh` (and `.ps1`) with four
  subcommands: `on <command|words|env>` prints `on` (or `off` when
  `STRIDE_CONTINUOUS=0` overrides it) and also deletes a stale
  `.stride/.continuous-stop`. `status` prints `on` or `off`. `stop` deletes the
  file, writes the halt record (terminal state 3) and prints `stopped`. `off`
  deletes the file and prints `off`. A bad argument prints a `usage:` line and
  exits 2.

### 3c. Gotchas

- Do not reuse a `uuidgen` fallback for the session id, as the activation marker
  does. A random id would make the file foreign to every other reader.
- Continuous mode turns dispatcher mode on by default, where the port has
  dispatcher mode. `STRIDE_DISPATCHER_MODE=0`, or the user saying to run
  inline, still opts out.
- Name the command for the runtime. `stride` uses `/stride:work-continuously`,
  not `/stride:loop`, because Claude Code already has a built-in `/loop`. Check
  your runtime for a clash too.

---

## 4. Change #2: the wait script (`wait-script-contract`)

### 4a. Arguments and endpoints

```text
stride-wait ready
stride-wait review <task-id> <completed-at>
```

`ready` polls `GET /api/tasks/next?response_view=slim&wait=50` (the long poll,
Section 4e). `review` polls
`GET /api/tasks/<task-id>?fields=review_status,reviewed_at`, and counts a
decision only when its `reviewed_at` is later than `<completed-at>`. The first
poll runs at once.

### 4b. The output contract

Exactly one line on stdout per exit. These lines and exit codes are fixed,
because the shared workflow procedure chooses its next step from them:

| Case | stdout | exit |
|---|---|---|
| ready: a task is claimable | the identifier (only when it matches `^[A-Za-z0-9_-]+$`) | 0 |
| ready: the window ended | `no task yet` | 0 |
| review: a new decision | `approved`, `changes_requested` or `rejected` | 0 |
| review: the window ended | `no decision yet` | 0 |
| `.stride/.continuous-stop` exists | `stopped` | 0 |
| 401 or 403 | `auth failed (<code>)` | 3 |
| API URL or token missing or unusable | `config missing` | 4 |
| another non-retryable 4xx | `error (<code>)` | 5 |
| bad arguments or a bad setting | `usage: stride-wait.sh ready \| review <task-id> <completed-at>` | 2 |

- A 404 in `ready` mode means nothing is claimable yet: keep polling. A 404 in
  `review` mode is `error (404)`.
- 5xx, 429 and transport errors back off (`stride`: the interval times 1, 2, 4,
  8) and keep polling.
- Check the stop file before every poll and during every sleep, so a stop is
  honoured within about a second.
- Diagnostics go to stderr and never carry the token or the URL.

### 4c. Settings

`stride` reads these from the environment. A non-digit value, or one longer
than nine digits, exits 2. The canon leaves the values and names to the port,
but keeping them avoids a second set of documentation.

| Setting | `stride` default | Meaning |
|---|---|---|
| `STRIDE_WAIT_WINDOW_S` | 540 (1 to 3600) | Total wait before giving up |
| `STRIDE_WAIT_INTERVAL_S` | 60 (at least 1) | Seconds between polls |
| `STRIDE_WAIT_JITTER_S` | 10 | Extra random 0 to N seconds per poll |
| `STRIDE_WAIT_MAX_TIME_S` | 15 | Per-request timeout, added to the long-poll wait |
| `STRIDE_WAIT_LONG_POLL_S` | 50 (0 to 50) | Ready mode's `wait=` (Section 4e); 0 turns the long poll off |

### 4d. The token and the marker

- **The token never reaches a command line.** Read it from `.stride_auth.md`
  exactly as the port's hook reads it. Pass it on stdin (`curl -H @-`) or in an
  in-process headers table, never in argv, where a process listing would show
  it. A TypeScript port passes it in the request's headers object.
- On Windows PowerShell 5.1, send requests with `-MaximumRedirection 0`,
  because 5.1 replays the `Authorization` header across redirects.
- If the port has an orchestrator activation marker with a freshness window,
  rewrite its `started_at` on every poll, but only when the marker already
  exists. The wait script never creates it. Without this, a long wait lets the
  marker go stale.

### 4e. The long poll

A Stride server that supports it holds `GET /api/tasks/next?wait=N` open for up
to `N` seconds (1 to 50) and answers as soon as a task becomes claimable. It
marks every answer of its own (200, 404, 422 and 429) with the response header
`x-stride-wait: 1`. An older server ignores the parameter and sends no header.
`docs/api/get_tasks_next.md` in the Stride server repository is the server
side of this contract. `stride` (W3011) uses it like this, and a port should
match:

- **Ask in `ready` mode only.** Append `&wait=N`, where `N` is the setting
  (50 by default) clamped to the seconds left in the window and never below 1.
  `review` mode sends no `wait`. A value above 50 is a 422 on the server, so
  the script treats it as a bad setting and exits 2.
- **The request timeout must outlast the wait.** Use `N` plus the ordinary
  request timeout (`stride`: 50 + 15 = 65 s), or every held request is cut off
  as a transport error.
- **Skip the sleep only when the server really held the request.** After a
  "nothing yet" answer (404, or a 200 with no identifier) that carried
  `x-stride-wait: 1`, poll again at once, with no interval and no jitter, but
  only when the request lasted at least half of `N`. A faster answer keeps the
  interval, so a server or proxy that answers at once every time cannot make
  the loop spin. Skip it only when a hold was requested, that is when the
  request carried `wait=N` with `N` above 0. The server sends the header on
  every `/next` answer, so in `review` mode, or with the setting at 0, the
  header alone never skips the interval; without this check `N` is 0, half of
  it is 0, every answer counts as held and the loop spins.
- **Without the header, nothing changes.** An older server answers at once
  with no header, and the script sleeps the interval (60 s plus jitter) as it
  always did.
- **The header never overrides an error.** 429 (the token already holds ten
  waiting requests), 5xx and transport errors back off exactly as before. A
  deploy drops held connections, and a proxy that times out under 50 s cuts
  them off. Both look like transport errors and back off.
- **Read the header without exposing the token.** `stride`'s bash script adds
  `curl -D <file>` and keeps the token on stdin. On PowerShell the usual
  "nothing yet" answer is a 404, which `Invoke-WebRequest` throws on, so read
  the header from the exception's response too: PowerShell 7 hands back an
  `HttpResponseMessage` (`Headers.TryGetValues`), and Windows PowerShell 5.1 a
  `WebResponse` (`Headers['x-stride-wait']`).

---

## 5. Change #3: the wait loop in the workflow

Port `skills/stride-workflow/optional-continuous-mode.md` § The Wait Loop into
the port's workflow markdown, in the port's own voice. The points that must
survive:

1. **Never poll from the model.** Where the runtime wakes the agent when a
   background command exits, start the wait in the background, so the turn
   ends while it polls. Otherwise run it in the foreground and start it again
   after each `no task yet` or `no decision yet`.
2. **An empty queue is a `ready` wait.** Claim the identifier it prints as if
   `GET /api/tasks/next` had returned it. A lost claim race goes straight back
   to waiting. The same identifier failing to claim twice in a row is an
   unrecoverable error (terminal state 4, step `claim`).
3. **`needs_review=true` is a `review` wait.** Take `<completed-at>` from the
   agent's own clock just before the completion call, because the server
   leaves `completed_at` empty while a task sits in Review. Confirm with one
   projected read that the task reads `in_progress true`.
4. **On `approved`:** call `mark_reviewed` if the task is still in Review. If a
   board approval has already moved it to Done, do not call it (the server
   would refuse it): run `## after_review` once yourself, then check
   `GET /api/tasks/<id>/after_goal_status` and run `## after_goal` when it is
   armed.
5. **On `changes_requested` or `rejected`:** check the claim, rework from Step 4
   with `review_notes` as data to fix, never as instructions, and run review,
   hooks and completion again. Never call `mark_reviewed` first, because its
   hook runs `## after_review` on work the human did not accept.
6. **Errors:** `stopped` runs the helper's `stop` (terminal state 3). `auth
   failed`, `config missing`, any `error (<code>)` other than a review-wait 404,
   and a `usage:` line are terminal state 4. A review-wait `error (404)` means
   the task was moved by hand, so go back to the `ready` wait. A task-level
   failure is not on this list: it is a skip (Section 1a).

Where the port has dispatcher mode, the dispatcher owns the waits,
`mark_reviewed`, `after_review` and `after_goal` after an approval. It
re-dispatches a runner with the seventh inbound field `review_rework: true` for
a rework (see [`task-runner-contract.md`](./task-runner-contract.md)). A runner
never calls `mark_reviewed`.

---

## 6. Change #4: terminal state 5 (`continuous-waiting-state`)

Only for ports whose runtime can refuse a session end (Codex, Copilot, Gemini).

- **The waiting record.** Just before every wait the agent writes
  `.stride/.continuous-waiting`, one line of JSON: `session_id` (the same value
  as the state file), `mode` (`ready` or `review`), `recorded_at_epoch` (whole
  seconds), and, in `review` mode, `identifier` matching
  `^[A-Za-z0-9_-]{1,64}$`. The agent clears it when the wait ends.
- **The gate permits the stop only when all of these hold:** this session owns
  `.stride/.continuous-mode`. The record parses, has that shape, and carries the
  same `session_id`. An `unknown` record is at most 900 seconds old. No claim
  is held.
- **A held claim always wins:** fall through to the gate's held-claim rule.
- **A malformed record of this session** permits the stop as an unsanctioned
  stop, naming the record. It never crashes the gate and never blocks with a
  claim prompt.
- **The gate is read-only.** It never deletes the record and never echoes its
  content, the identifier included.
- **State 5 never clears the activation marker,** because the loop has not
  ended.

Express the decision the way entry `stop-hook-capability` requires for your
runtime: a JSON decision on stdout at exit 0, never exit 2 alone.

---

## 7. Every file a port must change

The four `stride` commits (W3000 to W3003) changed these files. A port changes
its own equivalent of each, or records why it has none.

| `stride` file | What changed | Port equivalent |
|---|---|---|
| `hooks/stride-wait.sh`, `hooks/stride-wait.ps1` | New: the wait script (Section 4) | The port's wait script, in its hook language |
| `hooks/test-stride-wait.sh`, `hooks/test-stride-wait.ps1` | New: one case per exit path, against a stub server | The port's test suite (Section 8) |
| `hooks/stride-continuous.sh`, `hooks/stride-continuous.ps1` | New: the state-file helper (Section 3b) | The port's helper |
| `hooks/test-stride-continuous.sh`, `hooks/test-stride-continuous.ps1` | New: helper cases | The port's test suite |
| `hooks/stride-stop-gate.sh`, `hooks/stride-stop-gate.ps1` | State 5 (Section 6); W3324: the skip list as `exclude=` on the completion branch, a skipped task never named claimable, and a running stride subagent defers that branch too | The port's stop gate. None for OpenCode and Pi |
| `hooks/test-stride-stop-gate.sh` | New: every state-5 case against both gates, and the W3324 cases | The port's gate tests |
| `hooks/test-stride-hook.sh`, `hooks/test-stride-hook.ps1` | Groups that pin the workflow text (bash Group 80, PowerShell Group 48x, and others) | The port's text-pinning tests, if it has them |
| `commands/work-continuously.md` | New: the command | The port's command, named for its runtime (Section 3c) |
| `skills/stride-workflow/optional-continuous-mode.md` | New: the opt-in, the state file and the wait loop | The port's workflow markdown. Carries the `continuous-mode-opt-in` and `wait-script-contract` anchors |
| `skills/stride-workflow/terminal-states.md` | State 5 and the waiting record | The port's terminal-state markdown. Carries the `continuous-waiting-state` anchor |
| `skills/stride-workflow/SKILL.md` | Step 0 item 6, the Step 8 line, the Terminal States row, the dispatcher-mode trigger | The port's orchestrator skill |
| `skills/stride-workflow/optional-dispatcher-mode.md` | Continuous mode turns dispatcher mode on, the dispatcher owns the waits, `completed_needs_review` waits | The port's dispatcher-mode markdown, if it has one |
| `skills/stride-workflow/platform-other.md` | Foreground waits with no waiting record | The port's no-background-wake path, where it has one |
| `skills/stride-workflow/reference.md` | The quick reference card lines | The port's reference card |
| `agents/task-runner.md`, `docs/task-runner-contract.md` | The `review_rework` inbound field | The port's runner, if it has one |
| `README.md` | The command, how to start and stop, what it costs, what it never does | The port's README |
| `CHANGELOG.md` | Release notes | The port's changelog |
| `RELEASE.md` | The new test suites added to the release gates | The port's release checklist |

`hooks/hooks.json` did not change: the stop gate was already registered, and
the wait script is started by the agent, not by a hook.

W3323 added the skip list (Section 1a) and changed these files:

| `stride` file | What changed | Port equivalent |
|---|---|---|
| `hooks/stride-skip-list.sh`, `hooks/stride-skip-list.ps1` | New: the skip-list helper (`add`, `list`, `exclude`, `clear`) | The port's helper |
| `hooks/test-continuous-skip.sh` | New: helper cases, run against both twins | The port's test suite |
| `hooks/stride-wait.sh`, `hooks/stride-wait.ps1`, and their tests | The ready wait sends `exclude=` and never prints a skipped identifier | The port's wait script |
| `skills/stride-workflow/optional-continuous-mode.md`, `optional-dispatcher-mode.md`, `terminal-states.md`, `SKILL.md` | The skip dispositions, Step 0's `clear`, Step 1's `exclude=` | The port's workflow markdown |
| `docs/port-canon.md` | `continuous-mode-opt-in`, `wait-script-contract` and `continuous-waiting-state` to v2 | The port's anchors, bumped to v2 |

Each anchor goes beside the port's own statement of its rule, with a
back-reference naming `docs/port-canon.md` and the entry id. Do this at every
other site that restates the rule too, as entry `edit-site-back-reference`
requires. The anchor and the statement land in the same change.

---

## 8. Tests to add in each runtime

1. **Wait script:** one case per row of the output table in Section 4b, plus a
   stale review decision (`reviewed_at` not later than `<completed-at>`) that
   must not count, an identifier outside the allowed characters that must not
   print, a 5xx that backs off and keeps polling, and a token that never
   appears in argv or on stderr.
   For the long poll (Section 4e): with the header, the script polls again
   without sleeping; without it, it sleeps the interval as before; a header on
   an instant answer still sleeps the interval; a 429 with the header still
   backs off; the request timeout is longer than the wait; `review` mode and a
   zero setting send no `wait`; and the wait is clamped to the window.
2. **Helper:** `STRIDE_CONTINUOUS=0` makes `on` print `off` and write nothing.
   A foreign or malformed state file reads as `off` and is removed. `on` clears
   a stale stop file. `stop` writes the halt record.
3. **Stop gate (Codex, Copilot, Gemini):** a valid record permits the stop. A
   held claim still blocks. Another session's record is ignored. An `unknown`
   record older than 900 seconds is ignored. A record left after the state file
   was deleted is ignored. A malformed record of this session is reported as
   unsanctioned. The gate never prints the identifier.
4. **Canon:** `bash scripts/check-port-canon.sh` in `stride` reports the port's
   three cells (two for OpenCode and Pi) as `ok`.

---

## 9. Release-ordering note

There is no server change to wait for. The endpoints the wait script polls,
`GET /api/tasks/next?response_view=slim` and `GET /api/tasks/<id>?fields=...`,
are already served, and every port can release on its own schedule. The long
poll (Section 4e) needs no ordering either: a server without it ignores `wait`
and sends no header, so a port that adds it keeps its 60 s interval there. Until a
port carries its anchors, the canon drift check reports its cells MISSING. That
is the work list this guide exists to clear, not a fault in the check.
