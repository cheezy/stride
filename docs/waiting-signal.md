# When Claude Code tells the plugin that it is waiting for the user

**Status:** tested on 2026-12-25 for task **W3373**. No product code changed.
**Versions:** Claude Code 2.1.353 (the terminal program) and 2.1.354 (the copy
the desktop app runs). Every trial but one ran on both, and the hooks
behaved the same.

## The answer in short

- **The start of a wait is reliable.** `PermissionRequest` runs at once, for a
  permission prompt and for a question, in the main session, a subagent and a
  background subagent. In a subagent it says which one.
- **The end is not always reported.** An answer of yes has no event of its own,
  and interrupting a background subagent while it waits runs no hook until the
  user's next prompt. The later tasks need an expiry for the signal.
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
- **A question in plain text.** It cannot be told from a finished turn.
- **A sandboxed command's network prompt.** `PermissionRequest` does not run for
  it, only the `permission_prompt` notification (**docs**).
- **An MCP server's form**, unless `Elicitation` is hooked as well (**docs**).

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
