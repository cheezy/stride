# When Claude Code tells the plugin that it is waiting for the user

**Status:** tested on 2026-12-25 for task **W3373**. No product code changed.
**Versions:** Claude Code 2.1.353 (the terminal program) and 2.1.354 (the copy
the desktop app runs). Every trial but one ran on both, and the hooks
behaved the same. The end of a turn was tested on 2026-12-29 for task **W3404**
with 2.1.358, in
[When the turn ends while a task is held](#when-the-turn-ends-while-a-task-is-held).
**W3405** built that wait on the same day.

## The answer in short

- **The start of a wait is reliable.** `PermissionRequest` runs at once, for a
  permission prompt and for a question, in the main session, a subagent and a
  background subagent. In a subagent it says which one.
- **The end is not always reported.** An answer of yes has no event of its own,
  and interrupting a background subagent while it waits runs no hook until the
  user's next prompt. The later tasks need an expiry for the signal.
- **A turn that ends while a task is held can count as a wait**, if nothing the
  agent started still runs and no other event comes for 15 seconds.
- **Not tested:** a person clicking in either screen, and the yes answer. See
  [What was not tested](#what-was-not-tested).

## How to read the results

Each statement is marked:

- **Seen**: a hook wrote it to a log in a trial.
- **Docs**: it comes from the Claude Code
  [hooks](https://code.claude.com/docs/en/hooks) or
  [subagents](https://code.claude.com/docs/en/sub-agents) page, read on
  2026-12-25, and was not seen here.
- **Not known**: neither.

## Which hooks run when the wait starts

All **seen**, in both versions.

| Who asks | Permission prompt | Question (`AskUserQuestion`) |
|---|---|---|
| Main session | `PreToolUse`, then `PermissionRequest` in the same tenth of a second, then `Notification` (`permission_prompt`) 6 seconds later | The same three, with the tool name `AskUserQuestion` |
| Subagent | The same three | Cannot happen: subagents do not get the tool (**docs**) |
| Background subagent | The same three, even after the main session's turn has ended | Cannot happen (**docs**) |

- **Which agent:** in a subagent, `PreToolUse` and `PermissionRequest` carry
  `agent_id` and `agent_type`. In the main session they carry neither.
  `Notification` never names the agent.
- **Which call:** `PermissionRequest` has the tool name but no `tool_use_id`,
  so it cannot be matched to one exact call.
- **Two prompts:** two background subagents can wait at the same time, each with
  its own events. Two calls in one agent that both need permission are asked one
  after the other (seen with two `Bash` calls).
- **A question in plain text** is only a `Stop`, the same as any finished turn.
  No `idle_prompt` notification came in the 80 seconds after it. That was with
  the test host; the terminal's own screen may differ.
- **A form from an MCP server** is another way to wait for the user. It has its
  own events, `Elicitation` and `ElicitationResult` (**docs**), and was not
  tested.

## The terminal and the desktop app

| | Terminal | Desktop app |
|---|---|---|
| Program tested | 2.1.353 | 2.1.354, the app's own copy |
| How | Driven by a test host, not in its own screen | Driven by a test host, the way the app drives it (**docs**: the app answers prompts through the Agent SDK's callback) |
| Events | As in this page (**seen**) | As in this page (**seen**) |
| Its own screen | **Could not be tested** | **Could not be tested** |
| `permission_prompt` | Typing delays it, and it runs only when the user seems to be away (**docs**) | About 6 seconds after the request, whether or not the user types (**docs**; 6 seconds **seen**) |

## What runs after each answer

| Ending | Main session | Subagent | Background subagent |
|---|---|---|---|
| Yes to a permission prompt | No event for the answer. The tool runs, then `PostToolUse` or `PostToolUseFailure` (**docs**) | The same (**docs**) | The same (**docs**) |
| An answer to a question | `PostToolUse` for `AskUserQuestion`, then `PostToolBatch`, at once (**seen**) | Cannot happen | Cannot happen |
| No, and the agent goes on | `PostToolBatch`, at once if the call was the last one in its message. No `PostToolUse`, no `PermissionDenied` (**seen**, also for a question) | `PostToolBatch` with the `agent_id`, then `SubagentStop` when it finishes (**seen**) | The same as a subagent (**seen**) |
| No, and the turn stops | `Interrupt` with the reason `permission_denied`. No `Stop` (**seen**) | From the main session: `PostToolUseFailure` for `Agent`, `PostToolBatch`, `Stop`. No `SubagentStop` (**seen**) | Not known |
| Dismissed: the user interrupts | `Interrupt` with the reason `stop`. No `Stop` (**seen**) | From the main session: `Interrupt` with the reason `stop`. No `SubagentStop` (**seen**) | **Nothing.** The next event is the user's next prompt, and the next `Stop` lists no background task (**seen**) |
| Dismissed: the background task is stopped | Does not apply | Does not apply | Nothing for the subagent. The main session starts a new turn at once: `UserPromptSubmit`, then `Stop` (**seen**) |

Esc at a prompt, from the **docs**: in the main session it ends the turn with
`Interrupt` and `permission_denied`. For a background subagent it refuses that
one call and the subagent goes on.

A no is not reported by itself. `PostToolBatch` comes when **every** call in the
message is done. When a second call also needed permission, the first no was
followed by that call's own `PreToolUse` and `PermissionRequest`, and
`PostToolBatch` came 9 seconds later, after the second answer. When the second
call was a `Read`, it ran first (both **seen**).

When the test host closed its connection while a background subagent waited, the
subagent's events were the same as for a no (**seen**).

A yes to a slow command matters: `PostToolUse` comes when the command has
**finished**, so the signal would say "waiting" for as long as it runs. This
follows from the docs and was not seen.

## Actions that are allowed or refused automatically

| Case | Events | Starts a false wait? |
|---|---|---|
| Allowed with no prompt, by a rule or by auto mode | `PreToolUse`, `PostToolUse` (or `PostToolUseFailure`), `PostToolBatch` (**seen**) | No |
| Refused by a `deny` rule or by `dontAsk` mode | `PreToolUse`, `PostToolBatch` (**seen**) | No |
| Refused by auto mode | `PreToolUse`, `PermissionDenied`, `PostToolBatch` (**seen**) | No |
| Auto mode, but an `ask` rule matches | A real prompt, with the usual three events (**seen**) | It is a real wait |
| `claude -p` with nobody to answer | `PermissionRequest`, then `PostToolBatch` in the same tenth of a second (**seen**, 2.1.353 only) | Yes, for a moment |
| Answered by another `PermissionRequest` hook | The hook runs, so the event does too (**docs**) | Yes, for a moment |

## Events that look like an end but are not

All **seen**:

- While a background subagent waits, the main session goes on: its
  `PreToolUse`, `PostToolUse`, `PostToolBatch` and `Stop` all ran with the prompt
  still open. An event ends a wait only for the same agent.
- While a question was open in the main session, a `Read` from the same message
  ran and sent its own `PreToolUse` and `PostToolUse`. The same agent is not
  enough either.
- While one `Read` waited for permission, a second `Read` that needed none ran
  and sent its `PostToolUse`. The same tool is not enough either: the
  `tool_input` must match too. For an answered question it does not match,
  because the answers are added to it.

## How the results were obtained

A scratch project outside this repository had one logging hook on each of these
events: `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `PostToolBatch`,
`PermissionRequest`, `PermissionDenied`, `Notification`, `Stop`, `StopFailure`,
`SubagentStart`, `SubagentStop`, `UserPromptSubmit`, `Interrupt` and
`SessionEnd`. The trials behind the "nothing" results, and those for a stopped or
interrupted subagent, ran again with 33 of the 35 documented events hooked, all
but `WorktreeCreate` and `FileChanged`. The only new events were `SessionStart`
and `MessageDisplay`, and neither came at an answer.

The hook logged the time, the event name, the tool name, the agent type, the
notification type, the source and the reason, the permission mode, the type and
status of each background task, a short hash of the tool's input, the last four
characters of agent ids, and the names of the input's fields. It never logged a
command, a prompt's text or a full id. The commands were harmless: `touch`,
`pwd`, `ls`, `sleep`, and a `git push` in a repository with no remote. The allow
rule was given on the command line, because Claude Code ignores a project's allow
rules until the folder is trusted.

A small test host started each program and in most trials waited 9 seconds before
it answered, so that the 6 second notification could run:

```bash
claude -p --input-format stream-json --output-format stream-json --verbose \
  --permission-prompt-tool stdio --setting-sources project --strict-mcp-config \
  --no-session-persistence --model haiku   # sonnet for auto mode
```

It read each `can_use_tool` request and replied with `deny`, with `deny` and
`interrupt: true`, or with an `interrupt` or `stop_task` request of its own. It
answered the test's own question, and it **never approved a permission prompt**.
Most trials ran once per version, so timings are single measurements.

### What was not tested

- **Yes to a permission prompt.** Approving one is for the user, not for an
  agent, so the yes row is from the docs.
- **The terminal's own screen.** It first asks whether to trust the folder, which
  is also for the user to answer.
- **The desktop app's own window**, for the same reason: a person must answer.
- **A session that is killed** while it waits.
- **An MCP server's form** (`Elicitation`).

To close the first three, a person can put the logging hook in a scratch project,
open it in the terminal and in the app, and answer one prompt with yes (for
`sleep 20`), one with no and one with Esc.

## Recommendation

**Start the signal** on `PermissionRequest`, with no matcher. Store it under the
session and the `agent_id` (or "main" when there is none), with the tool name;
`AskUserQuestion` means a question, any other name a permission prompt. A new
`PermissionRequest` from the same agent replaces its old wait. Wait a second or
two before showing it, so that a prompt answered by a hook does not flash. Do not
start it on `Notification`: it is 6 seconds late, does not name the agent, and in
the terminal may not run (**docs**).

**End the signal** on the first of these:

| Event | Ends the wait of |
|---|---|
| `PostToolBatch` | The same agent |
| `PostToolUse` or `PostToolUseFailure` with the same tool name and the same `tool_input` (for a question, the tool name alone) | The same agent |
| `SubagentStop` | That subagent |
| `Interrupt`, `UserPromptSubmit`, `Stop` | The main session |
| `Stop` | Also every subagent whose `agent_id` is not an `id` in `background_tasks` |
| `SessionEnd` | Everything in the session |

The logs support the last `Stop` rule: with two background subagents waiting, one
was stopped, and the next `Stop` listed only the other, under an `id` that ended
in the same four characters as its `agent_id` (**seen**).

Do not end it on `PreToolUse`, or on another agent's events. The events carry no
time of their own, so if the hooks run in the background, each must stamp its own
start time, and two close events can still arrive out of order.

**What stays undetected:**

- **The moment of a yes.** The signal lasts until the approved tool finishes.
- **A no when other calls in the same message still have to run.** The signal
  lasts until they are done or one of them asks in turn.
- **A subagent that is stopped or interrupted while it waits.** It sends no event
  of its own. After a stop, the main session's next `Stop` clears it a second or
  two later. After an interrupt, that `Stop` comes only once the user has sent
  another prompt, so the signal needs an expiry.
- **A sandboxed command's network prompt.** `PermissionRequest` does not run for
  it, only the `permission_prompt` notification (**docs**).
- **An MCP server's form**, unless `Elicitation` is hooked as well (**docs**).

A question in plain text cannot be told from a finished turn. While a task is
held it does not have to be, and since W3405 it is shown: see
[below](#when-the-turn-ends-while-a-task-is-held).

So the later tasks can rely on the start, for background subagents too, but
**they must not treat the end as exact**: show "waiting since", and let it
expire.

## Checked with the finished plugin

For task W3378 the same kind of test host ran Claude Code 2.1.353 with the
plugin's own hooks and a stand-in server. It refused a permission prompt of the
main session, answered a question, and refused a prompt of a background subagent
after the main session's turn had ended. Each time the server got one start about
a second after the prompt and one end within half a second of the answer
(**seen**, one run each). A yes to a permission prompt is still not tested.

## When the turn ends while a task is held

**Tested** on 2026-12-29 for task **W3404** with Claude Code 2.1.358. On the test
computer the `claude` command now runs the desktop app's own copy, so there was
one program to test. Two of the trials were repeated and gave the same events.
No product code changed. The marks are those of [How to read the results](#how-to-read-the-results),
with the docs read on 2026-12-29.

An agent often waits by ending its turn with a question in plain text. The only
event is `Stop`, so the question is what `Stop` tells a hook.

### What `Stop` carries

- **`background_tasks`** lists what the agent started and is still running. It
  was there on every `Stop`, and empty when nothing ran (**seen**).

  | `type` | Started by | Fields besides `id`, `type`, `status` and `description` |
  |---|---|---|
  | `subagent` | `Agent` in the background | `agent_type` (**seen**) |
  | `shell` | `Bash` in the background | `command` (**seen**) |
  | `monitor` | `Monitor` | `command` (**seen**) |
  | workflow, teammate, cloud session, MCP task | | Not tested (**docs**) |

- **`status`** was `running` in every entry (**seen**). A task that had finished
  or been stopped was no longer in the list (**seen**), so `running` is the only
  status that means "still working". The docs name no others; whether there are
  any is **not known**.
- **`stop_hook_active`** is `false` on the first `Stop` of a turn and `true` on
  each later one in the same turn, also when the agent used a tool in between.
  The next prompt sets it back to `false` (**seen**).
- **`session_crons`** lists the session's scheduled prompts (**docs**). It was
  empty in every trial (**seen**).
- **`SubagentStop` is not a substitute.** Its own `background_tasks` still lists
  the subagent that is stopping, as `running` (**seen**).

### A `Stop` that the Stride Stop gate refuses

The plugin's own `stride-stop-gate.sh` ran against a stand-in server that said
the task was held. All **seen**:

| Step | `stop_hook_active` | Gate |
|---|---|---|
| The agent asks in text and stops | `false` | Refuses |
| It asks again and stops, 2 to 3 seconds later | `true` | Lets it through |
| The user answers, the agent asks again and stops | `false` | Refuses, for the second time |
| It asks again and stops | `true` | Lets it through |
| The user answers once more, the agent stops | `false` | Lets it through: it refuses one task twice at most |
| The agent stops while a `stride:task-runner` runs | `false` | Lets it through |

- **No event says that a `Stop` was refused**, and the input looks the same
  either way. `false` came with refused and with allowed stops, and so did
  `true`, with a stand-in gate that refused twice. A hook can tell them apart
  only by what comes next, or by being the gate itself.
- **Hooks for one event run in parallel** (**docs**). In the trials the logging
  hook had finished before the gate decided, about a tenth of a second later
  (**seen**).
- **The next event** after a refused stop is the agent's next `PreToolUse`, or
  the next `Stop` if it only writes text (**seen**).
- **How long until then:** 1 to 3 seconds in the trials (**seen**). Those used a
  small model, so the times in this project's own session records were read too.
  They hold 281 refused stops, 280 of them with something after. The records do
  not log hooks: the time of the next tool call, or of the turn's last text,
  stands for the event.

  | What came next | Count | Median | 9 in 10 within | Longest |
  |---|---|---|---|---|
  | A tool call | 23 | 3.2 s | 6.7 s | 9.7 s |
  | The next stop | 257 | 1.8 s | 3.2 s | 7.6 s |

  A long answer or long thinking after a refused stop could take longer, with no
  event in between.

### When a background task finishes

- **The first event of the new turn is `UserPromptSubmit`**, although the user
  typed nothing (**seen** for a subagent, a shell command and a monitor). For a
  subagent, its own `PostToolBatch` and `SubagentStop` come just before.
- The new turn then ends with a `Stop` of its own, which no longer lists the
  finished task and has `stop_hook_active` `false` (**seen**).
- If the task finishes while the agent still works, `UserPromptSubmit` comes in
  the middle of that turn, with the same `prompt_id` (**seen**).
- No field says that nobody typed. The prompt's text has
  `<task-notification` near its start (**seen**), but a hook would have to read
  the prompt.

### A turn that ends while a task runner still works

- `Stop` lists the runner: type `subagent`, status `running`, `agent_type`
  `stride:task-runner`, and an `id` that ends in the same four characters as its
  `agent_id` (**seen**).
- The runner's own events go on after that `Stop`, each with its `agent_id`
  (**seen**).
- When the user writes in the meantime, `UserPromptSubmit` comes, and the next
  `Stop` lists the runner again (**seen**).

### The desktop app's next-step tool

The app can offer the agent a tool, `mcp__ccd_turn__wrap_up`, that shows a
question with buttons. It could not be hooked in the app, so a stand-in MCP
server offered a tool with the same name and a `blocked` flag.

- **The hooks** are those of any tool: `PreToolUse`, `PostToolUse` and
  `PostToolBatch`, then the turn's `Stop` about a second later (**seen** with the
  stand-in; for the app's own tool, **not known**).
- **The flag can be read alone.** It is one field of `tool_input`, and a hook can
  test just that field. The question, the recap and the buttons are in the same
  input, so the hook receives them, but it need not use or log them (**seen**).
- **The flag must not start the wait.** This project's session records hold 154
  calls of the real tool. Of the 60 that asked something, 28 set `blocked` to
  true and 32 left it out. An agent is not always given the tool, either. The
  `Stop` that follows says the same for every agent.
- **The refused pattern**, a call with `blocked`, a stop, the question again and
  a second stop, gives `PreToolUse`, `PostToolUse`, `PostToolBatch`, `Stop`
  (`false`, refused), `Stop` (`true`, allowed) (**seen**). Nothing follows the
  second `Stop` until the user answers. The records show the same order: 12 of
  the 28 blocked calls were followed by a refused stop.

### How these results were obtained

The method is that of [How the results were obtained](#how-the-results-were-obtained):
a scratch project outside this repository, a logging hook on 18 events, a test
host and harmless commands (`sleep`, `echo`). The hook logged event names, field
names, true or false values, the type and status of each background task, hashes,
and the last four characters of ids. For a prompt it logged the length, a hash and
whether it was a task notification. The `stride:task-runner` was a scratch agent
of that name that only slept. No permission prompt was answered with yes. From the session records only counts, field names, true or
false values and times were read.

Not tested: the app's and the terminal's own screens, a scheduled prompt, workflows,
teammates, cloud sessions, and a session that is killed.

### Recommendation for the turn-end wait

**Start** a wait of kind `question` on the main session's `Stop` (no `agent_id`)
when all of these hold:

1. The session holds a task.
2. No entry of `background_tasks` has the status `running`, whatever its type.
3. `session_crons` is empty: a scheduled prompt starts the agent again by itself.
4. The Stop gate let the stop through. The gate keeps the number of its refusals
   in `.stride/.stop-gate-blocks`. W3405's hook copies that line at the `Stop` and
   compares it after the 15 seconds: a line that is unchanged or gone means that
   the gate refused nothing. The two hooks run in parallel, but the hook copies the
   line before anything else and the gate asks the server before it refuses. If the
   gate ever won, the agent's next tool call would end the false wait. A project
   without the gate gets the same answer.
5. **15 seconds** have passed with no other event of the main session. The gate
   is not the only hook that can refuse a stop, and the longest gap measured was
   9.7 seconds.

Do not use `stop_hook_active`, the text of the last message or the next-step
tool's flag to decide. Do not wait for the `idle_prompt` notification: none came
in the 78 seconds after a question (**seen**).

**End** it on the first of these:

| Event | Why |
|---|---|
| `UserPromptSubmit` | The user answered, or a finished task started a new turn |
| `PreToolUse` of the main session (no `agent_id`) | The agent went on after a refused stop. For a permission prompt this event must still not end the wait |
| `Interrupt`, `PostToolBatch` of the main session | Added by W3405. The agent worked or was stopped after the `Stop`, so the wait is over even if its `PreToolUse` was missed |
| `SessionEnd` | Nobody is there to wait |

A new `Stop` of the main session during the 15 seconds starts them again. Once
the wait is shown, a later `Stop` leaves it as it is, unless it now lists a
running task. An event with an `agent_id` never ends it.

**Keep it apart from the permission wait.** Today a `Stop` ends the main agent's
wait, and the hook that does so runs in parallel with the gate. If both used the
same wait file, that hook could delete the wait the gate has just started. So the
turn-end wait needs a file of its own, which `Stop` does not end.

**What stays undetected:**

- **A question while something still runs.** A development server started in the
  background hides every wait until it is stopped.
- **Any wait while a scheduled prompt exists**, however far off it is.
- **The first 15 seconds** of a wait.
- **A turn that ends with an API error or a usage limit.** `StopFailure` runs
  instead of `Stop` (**docs**).
- **A turn the user interrupts**: `Interrupt`, and no `Stop`. The user is there.
- **Why the turn ended.** An agent that stops without a question while it holds a
  task is shown as waiting too. That is right: only the user can start it again.
- **A session that is killed** sends no event, so a wait already shown stays until
  it expires. The turn-end wait needs the same expiry as the permission wait.

**A false wait is still possible** when another hook refuses the stop and the
agent then thinks or writes for more than 15 seconds. The next event ends it.
