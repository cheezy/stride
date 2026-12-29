# Security Model

This document describes what the **stride** Claude Code plugin does at runtime,
written for a security reviewer evaluating it for the plugin directory. Every
claim here is backed by the plugin's own code — primarily
[`hooks/stride-hook.sh`](hooks/stride-hook.sh),
[`hooks/stride-skill-gate.sh`](hooks/stride-skill-gate.sh), and
[`hooks/hooks.json`](hooks/hooks.json) (with behaviorally equivalent
PowerShell variants `*.ps1`).

## Trust boundary (read this first)

- **What runs on your machine:** only the shell commands **you** write in your
  project-local `.stride.md` file, plus a small set of read-only `git` commands
  and the `curl` requests the plugin makes itself (listed below). The plugin
  ships **no** hook commands of its own to execute against your code.
- **What leaves your machine:** requests to the Stride server **you** name in
  `.stride_auth.md`: the task's per-file diff, small fixed progress reports, and
  a few reads of a task's state and attachments. One more request, with no token,
  reads the plugin's own published version from GitHub. The full list is in
  [What data leaves the machine, and where](#what-data-leaves-the-machine-and-where).
- **Where your secret lives:** a project-local `.stride_auth.md` file that you
  create and that is **never committed** (documented in the README). The plugin
  reads it; it never bundles, prints, or logs the token.
- **What the plugin does NOT do:** no telemetry/analytics to anyone but your
  Stride server, no lasting background process (a progress report runs in one
  that ends within 2 seconds, and the wait for new work runs only when you start
  it), no auto-update of itself, no arbitrary code execution beyond the
  `.stride.md` sections you author, and no credential access from the skill gate.

## What the plugin installs

Skills, subagents, and slash commands (all Markdown — instructions for the
agent, not executable code), plus two hook scripts wired via `hooks.json`. The
only executable surface is those hook scripts.

## What runs at runtime

`hooks.json` registers these tool hooks, all matching tool **events** (not arbitrary
triggers):

| Event | Matcher | Script | Timeout |
|-------|---------|--------|---------|
| `PreToolUse` | `Bash` | `stride-hook.sh pre` | 900s |
| `PostToolUse` | `Bash` | `stride-hook.sh post` | 900s |
| `PreToolUse` | `Skill` | `stride-skill-gate.sh` | 10s |
| `PreToolUse` | `Agent` | `stride-hook.sh agent-step` | 5s |
| `PostToolUse` | `Agent` | `stride-hook.sh agent-step-post` | 5s |
| `PreToolUse` | `*` | `stride-hook.sh heartbeat` | 5s |
| `PostToolUse` | `*` | `stride-hook.sh heartbeat-post` | 5s |
| `PermissionRequest` | none | `stride-hook.sh user-wait` | 5s |
| `PostToolBatch`, `SubagentStop`, `Interrupt`, `UserPromptSubmit`, `SessionEnd` | none | `stride-hook.sh user-wait-end` | 5s |
| `Stop` | none | `stride-hook.sh user-wait-stop` | 5s |

**The heartbeat entries (W3188)** run on every tool call but do almost nothing:
the `heartbeat` phase never reads the tool input on stdin (with one exception
after its post, in "The waiting signal" below), and it returns at
once unless a task is claimed (`TASK_ID` and `TASK_CLAIM_ID` in
`.stride-env-cache`) and 60 seconds have passed since the last heartbeat
(`.stride/.heartbeat-last`). Then it posts one fixed body,
`{"claim_id":…,"agent_name":…,"events":[{"step":"heartbeat"}],"client":{…}}`,
to `/api/tasks/<id>/activity` at the **API URL** in `.stride_auth.md` (https,
or plain http to `localhost` or `127.0.0.1` only) with that file's token, from a background process capped at 2 seconds, and exits 0
whatever happens. The token reaches curl on stdin, never in argv. Nothing from
the tool call, the task text or the response is ever sent or executed; failures
are logged as fixed fields (task id, status, error code) to
`.stride/heartbeat.log`. A `409` stops heartbeats for that claim. Turn it off
with `STRIDE_LIVE_REPORTING=0` (or `false`, `off`, `no`) or a
`live_reporting: off` line in `.stride.md`.

**The stop notice (W3189).** A `409` with the error code `claim_released`,
`claim_expired` or `not_claim_holder` also leaves `.stride/.heartbeat-notice`
(the task and claim ids and that code). The PostToolUse entry runs the
`heartbeat-post` phase, which prints it to the agent once as fixed text,
`this task is no longer yours - stop and run the next-task step`, through
`additionalContext` and `systemMessage` with exit 0, so the tool call is never
blocked. Nothing from the server's response is echoed, and a notice for an
older claim of the task is dropped. While a hook section runs its commands,
the same heartbeat is posted between commands once the last is over 60 seconds
old; it never sends what a command printed.

**The session signal (W3261).** While no task is claimed (no claim in
`.stride-env-cache`, or one a `409` stopped or a successful completion recorded
in `.stride/.heartbeat-completed`), the same entries post
`{"session_key":…,"agent_name":…,"activity":…,"client":{…}}` to
`/api/agent_sessions/signal` instead, at most once a minute, under the same
`.stride_auth.md`, https-or-loopback, token-on-stdin, 2-second, never-fatal
and opt-out rules. Only the SHA-256 of the session id leaves the machine: the
Bash hook reads `session_id` (and nothing else) from its input, hashes it and
stores only the hash in `.stride/.session-key`, since the heartbeat phase never
reads stdin. `activity` is only ever `after_review` or `after_goal`. Nothing
from the server's response is printed to the agent or logged beyond a status
and an error code.

**The step events (W3273, W3274).** While a task is claimed the plugin also
posts fixed step events to the same `/api/tasks/<id>/activity` route under the
same rules: `claim` finished after a successful claim, `complete` started (plus
a `skipped` event per undispatched subagent) just before the completion, and
`explorer`, `planner` and `reviewer` started and finished around each dispatch
of `stride:task-explorer`, the `Plan` subagent and `stride:task-reviewer`. The
last three come from the `Agent` entries (`agent-step` and `agent-step-post`),
the only live-reporting path that reads the tool input on stdin besides the
waiting signal below. It extracts
exactly two values, `tool_input.subagent_type` and `tool_use_id`, and checks
each against a fixed charset. In bash, `jq` reads stdin and does both, so the
dispatch prompt and description never reach a shell variable. The PowerShell
hook holds the raw input in memory only until it is parsed, then extracts the
two values and checks them after parsing; it drops the raw text at once. In
neither runtime are the prompt and description extracted into a value, written
to a file or sent, so task text or a token in them cannot leave the machine. The
`tool_use_id` only names local files under `.stride/` (a start-time stamp and a
sent marker) and is never sent; any other subagent type, or no claimed task,
sends nothing. Both entries always exit 0 and print nothing, so they never
block a dispatch, and the `Agent` tool stays ungated.

**The hook outcomes (W3280).** While a task is claimed, the `after_doing`
section and, for a task that waits for review, the `before_review` section post
`started`, `finished` or `failed` to the same route, with an attempt number and
the section's duration. A `failed` event carries `failed_command`: the command
line from `.stride.md` that failed, cut to at most 200 code points. **It never carries
the command's stdout, stderr or any other output.** A command line can hold a
secret (an inline token in `.stride.md`), so the server redacts token,
password and URL-credential shapes in it before storing it. Those shapes need a
whole token, so the plugin cuts a line over 200 code points at the end of the
last whole word, dropping a token the cut would split instead of sending a
fragment the redaction could no longer recognise. The plugin keeps it
off `curl`'s argv by sending the body from a 0600 file, as it does every step
post, and never writes it to `.stride/heartbeat.log`. The attempt files under
`.stride/` (`.hook-attempt.<task>.<claim>.<hook>.<n>`) are empty. The posts run
in the foreground and share one 2-second budget per hook run: the first that
gets no answer, or leaves less than a second of it, stops the rest, so a slow or
unreachable server holds a hook for 2 seconds at most; nothing they do changes
a hook's exit code or output.

**The waiting signal (W3378).** While a task is claimed, a permission prompt or
a question posts `{"step":"user_wait","state":"started","kind":…}` to the same
route, and `{"step":"user_wait","state":"finished"}` when the agent goes on.
`kind` is only ever `permission` or `question`. The hooks read their input on
stdin, which holds the command or question being asked. They extract four
things: the event name, whether the tool name is `AskUserQuestion`, `agent_id`
and the ids in `background_tasks`. The event name and `agent_id` are checked
against a fixed charset; the ids are only compared with those already recorded. In
bash, `jq` reads stdin and does all of it, so nothing else reaches a shell
variable; the PowerShell hook holds the raw input in memory only until it is
parsed. No prompt text, command, tool name or session id is sent, written to a
file or logged. The agent id only names a file under `.stride/`
(`.user-wait.<task>.<claim>.<agent>`, which holds the kind) and is never sent.
The hooks print nothing and always exit 0, so they give no permission decision:
they can neither approve nor refuse the prompt, block a stop nor change the
user's prompt. The post runs in the background under the heartbeat's auth,
2-second and opt-out rules.

**The end of a turn (W3405).** `Stop` starts a wait of kind `question` 15 seconds
after the main agent's turn ended while it holds a task. For it the hook reads two
more facts: whether a background task still runs, from its `status`, and whether
`session_crons` is empty. The last message is never read into a value, sent or
written. Its file `.user-wait.<task>.<claim>.turn` holds a time and the first line
of `.stride/.stop-gate-blocks`. While that file exists, the `heartbeat` phase
reads the event name and `agent_id` of a `PreToolUse`, and nothing else of the
tool input, to end the wait when the agent goes on.

### Lifecycle dispatch

`stride-hook.sh` inspects the **intercepted Bash command** to decide whether it
is a Stride API call and, if so, which lifecycle phase it is in. The routing is
a simple URL-pattern match:

- `post` + `…/api/tasks/claim` → `before_doing`
- `pre` + `…/api/tasks/:id/complete` → `after_doing` *(blocking)*
- `post` + `…/api/tasks/:id/complete` → `before_review`
- `post` + `…/api/tasks/:id/mark_reviewed` → `after_review`

If the command matches none of these patterns (any ordinary `git`, `ls`, build
command, etc.), the hook exits cleanly and does nothing. **The hook only acts on
Stride API calls.**

### What actually executes

For a matched phase, the hook reads the **same-named section from your
project-local `.stride.md`** (e.g. the fenced `bash` block under
`## after_doing`) and runs the commands you put there. These commands are
**user-authored**: the plugin does not inject or substitute commands of its own
into them. A missing `.stride.md` or an empty section is a silent no-op.

Beyond running your `.stride.md` commands, the only commands the plugin itself
executes are read-only bookkeeping for the per-file diff feature:

- `git rev-parse HEAD` (record the claim-time base commit)
- `git diff` / `git ls-files --others --exclude-standard` (compute the
  working-tree diff since that base, including untracked files)
- the `curl` requests below
- `rm -f` of its own scratch files (`.stride-changed-files.json`,
  `.stride-diff-upload-state`, `.stride-env-cache`)

## What data leaves the machine, and where

These are all the requests the plugin's hooks and scripts make:

| Request | When | What it sends |
|---------|------|---------------|
| `PUT /api/tasks/{id}/changed_files` | before and after the `after_doing` section, and once more if that upload failed | the task's per-file diff |
| `POST /api/tasks/{id}/activity` | while a task is claimed | the fixed progress reports described above |
| `POST /api/agent_sessions/signal` | while no task is claimed, at most once a minute | the session signal described above |
| `GET /api/tasks/{id}/attachments/{id}` | after a claim that lists attachments | nothing |
| `GET /api/tasks/{id}/after_goal_status` | after a completion or review whose reply was cut short | nothing |
| `GET /api/tasks/{id}` and `GET /api/tasks/next` | when the agent stops, to see whether work is left | the identifiers to leave out, in the address |
| `GET /api/tasks/next` and `GET /api/tasks/{id}` | in `stride-wait`, the wait for new work or a review | the identifiers to leave out, in the address |
| `GET` of the `stride-marketplace` catalog on GitHub | once when the agent starts working on tasks (`check-plugin-current`) | nothing, and **no token** |

These rules hold for every request that carries the token:

- **The address and the token come from `.stride_auth.md` together.** If either
  is missing or holds a character that does not belong in it, nothing is sent.
  Neither is ever taken from the text of a command the agent runs or from an
  environment variable.
- **The address must be `https`.** Plain `http` is accepted only for `localhost`
  and `127.0.0.1`, spelled exactly so, and such a request does not go through a
  proxy set in your environment.
- **The token and the diff never appear in curl's arguments**, which other
  programs on the computer can read. curl gets the token on standard input, and
  the diff from a temporary file only you can read. It is deleted after the
  request, or when the hook is interrupted; only a hook killed outright can
  leave it behind.
- **Your curl settings file is ignored** (`curl -q`), and every request has a
  time limit.
- **Redirects are not followed**, so the token cannot be carried to another
  server.

About the diff:

- **Payload** is the working-tree diff for the current task (a JSON array of
  `{path, diff}` entries, base64-wrapped only so an edge request filter does not
  misread a code diff as an attack). It contains your code changes for the task
  — the same diff a reviewer sees in Stride. Binary files are replaced with a
  placeholder and large diffs are truncated at 500 lines.
- **A file named `.stride_auth.md` is never in it**, in any folder and in any
  letter case, whether or not git tracks or ignores it. A submodule appears only
  as its commit. A copy under another name is an ordinary file, so keep such
  copies out of the project.
- The upload is **non-fatal**: a failed PUT warns on stderr and never blocks
  your work. Its bookkeeping file records only the task id, the HTTP status,
  the base commit and whether the diff was narrowed to the task's own commits —
  **never** the URL or token.

Network calls made by **your own `.stride.md` commands** (e.g. a `gh pr create`
you wrote) are your configuration, not the plugin's, and pass through untouched.

## Token & credential handling

The bearer token and API URL are read at runtime from one place, the
project-local `.stride_auth.md`: its `**API URL:**` and `**API Token:**` lines. A
`**Local API Token:**` line is **not** read. There is no fallback: without a
valid pair the plugin sends nothing, and your hook sections still run.

There is **no hardcoded credential anywhere in the plugin**, and the resolver
does not read process environment variables. curl receives the token as an
`Authorization` header on standard input (`-H @-`); PowerShell passes it inside
its own process. It is **never** echoed, written to stdout/stderr, or stored in
any scratch file. `.stride_auth.md` is user-created
and the README explicitly instructs that it must never be committed.

A full credential-hygiene sweep of this repository (no tracked secrets, no
hardcoded credentials, no token literal in git history) is recorded in
[`SUBMISSION-AUDIT.md`](SUBMISSION-AUDIT.md).

## Project folders made by someone else

The hooks run in every project you open, on every tool call, so the files in a
project folder are not trusted.

- **No write follows a link.** The hooks and scripts write their state files (in
  `.stride/`, plus `.stride-env-cache`, `.stride-changed-files.json`,
  `.stride-diff-upload-state` and `.stride-dirty-baseline`) to a temporary file
  and rename it into place, or create them only where nothing exists. A link in
  the place of one is replaced, or taken as an existing marker, and what it points
  at is left alone. `heartbeat.log` and the skip list are appended to only while
  they are regular files.
- **The agent's own commands** write a few files in `.stride/` as the skills say
  (the workflow marker, the saved server reply, the halt record, reports) with a
  plain `>` or `tee`. Before every Bash command the hook removes the links in
  `.stride/`, whatever their names, and those one folder down. A download into
  `.stride/attachments/` through a link is refused instead.
- **A `.stride` that is a link is not used.** The hooks write, delete and send
  nothing on the strength of it, and the claim says so on standard error. The
  workflow stops at its first step and asks you to make it a real folder. Your
  `.stride.md` commands still run. The skill gate still reads its marker there.
- **`.stride-env-cache` is data.** Only the names the plugin itself writes are
  taken, each with one complete quoted value, and no part of the file is run. A
  file that ends inside a quote loads nothing. A commit range from it that `git`
  could read as an option is not used.
- **Your `.stride.md` is still yours to read first.** Its commands run when you
  claim and complete tasks, so review it in a project you did not write.

## The skill gate (`stride-skill-gate.sh`)

A purely **local** PreToolUse gate on `Skill` invocations. It reads a marker
file (`.stride/.orchestrator_active`) that the workflow orchestrator writes, and
**blocks** a fixed list of six internal sub-skills from being invoked directly
outside the orchestrator (returning exit 2). Everything else is allowed. The
gate makes **no network calls and touches no credentials** — it is a workflow
guardrail, not a security control over your data. It can be bypassed for
debugging with `STRIDE_ALLOW_DIRECT=1`.

## Blocking semantics & failure modes

| Hook | Blocks the action? | On failure |
|------|--------------------|------------|
| `after_doing` | **Yes** (PreToolUse, exit 2) | Your quality gate failed — completion is blocked until you fix it |
| `stride-skill-gate` | **Yes** (PreToolUse, exit 2) | A guarded sub-skill was invoked outside the orchestrator |
| `before_doing` / `before_review` / `after_review` | No | Logged; work continues (the diff upload self-heals on a fresh budget) |

Missing tools or files degrade gracefully: no `.stride.md`, no `git`, no `jq`,
or a failed diff capture all resolve to a silent no-op or an empty snapshot —
never a crash and never a blocked action (except the two intentional gates
above).

## Cross-platform parity

The PowerShell variants (`stride-hook.ps1`, `stride-skill-gate.ps1`) implement
the **same** model with no security-relevant drift: same lifecycle dispatch,
same `.stride_auth.md`-only credentials, same address rule, same refusal to
follow a redirect, same requests (through
PowerShell's own web calls rather than `curl`), same
marker-based skill gate. On native Windows the `.sh`
entrypoint delegates to the `.ps1` script so behavior is consistent everywhere.

## Reporting

Security concerns about this plugin can be raised via the issue tracker at
<https://github.com/cheezy/stride>.
