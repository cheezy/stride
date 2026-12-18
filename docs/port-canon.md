# Port canon — the rules every Stride port must carry

**Status:** Normative. This file is the schema of record for **which rules cross
port boundaries**, what each one requires in substance, and which ports owe it.
It is consumed by the drift check, which reads the fenced JSON blocks below and
reports, per rule and per port, whether the port carries the rule at its current
version.

**The rule in one line:** the canon owns *substance and applicability*; each port
owns *voicing*. Two ports satisfying the same entry in different words are both
compliant — that is the D240 per-port shaping precedent, and requiring
byte-identical text across ports would contradict it.

> **Scope.** This file governs cross-port rules only. It does not own the
> completion payload (`stride/skills/stride-completing-tasks/SKILL.md`), the
> reviewer block (`stride/agents/task-reviewer.md`), or the lifecycle
> (`stride/skills/stride-workflow/SKILL.md`). Where an entry restates a rule
> those files define, they remain the source and this file cites them by path.
> An entry's job is to say *that the rule crosses ports and who owes it*, not to
> become a second definition that can drift from the first.

## Release gate

`scripts/check-port-canon.sh` is what reads this file and reports the fleet
against it. It is a release-time step rather than an automatic one: nothing
runs it for you, and `stride/README.md` documents how to invoke it and what its
exit codes mean. Run it before cutting a port or catalog release, and read a
non-zero result as blocking. This section deliberately stops here — the
checker's contract belongs to the script and its README entry, and restating it
would create exactly the second copy the Scope note above forbids. What this
section does carry, below, is the disposition of findings raised against the
gate itself — a record, not a contract.

> **Two findings from the W2108 audit sat deferred with no owner, and both are
> now closed.** One: `head -1` collapsed multiple anchors for a single id — one
> auditor read that as a suppressed STALE tier, another independently judged it
> defensible. Two: the canon self-exclusion matched an exact path string, so an
> aliased `--ports-parent`, or a vendored copy of this file inside a port, would
> have credited that port with every anchor it found. Both were filed rather
> than patched, because each was read as a judgement call about intent rather
> than a defect. **D293** closed both, with self-test cases that fail against
> the pre-fix script; the measurements and the bash/PowerShell split stay in the
> script header, beside the code they describe. What belongs *here* is the
> disposition itself. A finding deferred by an explicit decision has no owner
> and no expiry while it lives only in a script comment — which is how these two
> outlived three rounds and became more wrong than when they were filed. Record
> the decision in the entry it governs, or in this section when it governs the
> gate rather than a rule.

> **The fleet scan stays out of the pass/fail suite, and the reason changed
> under it.** Until W2121 the script's own header gave its exit-1 result as the
> justification — anchors were still MISSING fleet-wide, so wiring it in would
> have installed a permanently-red gate. W2119 closed the last of
> the last of those cells, and the scan no longer reports drift, which retires
> that reason entirely. Take the result from a live run, not from this
> sentence.
> It is not wired in anyway, on grounds that do not depend on the tally: a bare
> run measures eleven subjects -- this repository, eight sibling ports and two
> vendored catalogs -- ten of which this repo does not control, so a red result
> usually means another repository has work in flight rather than that the
> change under test broke anything, and STALE is the correct intermediate state
> of a deliberate version bump rather than a fault. A recorded deferral is not
> one of the grounds — deferred cells cannot make the script exit non-zero.
> What is gated is `--self-test`, which is hermetic. Revisit this if the scan
> ever gains a mode scoped to a single repository. The precondition this
> paragraph used to name for that, **D301**, is now met: both halves refuse a
> `--ports-parent` or `--canon` that does not resolve, physically, under the
> repository's parent directory or the system temp directory, with the existing
> exit-2 `GATE ERROR`, before reading either path, and apply the same test to
> each port and catalog directory, since a symlinked one is descended. So the
> overrides can no longer aim the walk at an arbitrary directory, and the
> tokenizer's syntax errors report position rather than echoing the token.
> Schema-validation messages still name the value they refuse. One residual is
> stated rather than closed: the system temp directory is an allowed root, and
> on a host where that is a shared `/tmp` any local user can write a tree there
> for the scan to walk. Wiring the scan in is still a decision for the grounds
> above; this one no longer blocks it.

> **The last two `deferred` cells were the failure this file exists to
> prevent, occurring inside this file.** `deferred` is the only status the
> checker excludes from every check: its branch in the per-entry loop runs
> before the property branch, before the anchor sweep and before the
> `not_applicable` UNEXPECTED sweep, and it records an empty message, so the
> cell prints no line and appears only in the tally. An anchor placed on one --
> claiming a compliance this file says the port does not have -- would have
> been reported neither ok nor UNEXPECTED, and the run would still have exited
> 0. Two of fifty-seven cells sat in that state while the run reported nine
> clean repositories. **D302** re-statused both to `not_applicable`, which is
> what the definitions require for a structural fact that makes a rule
> unreachable, and which IS swept. The disposition worth recording is not the
> status change but what produced it: the rows were being defended in the
> prose of one status while recorded under another, and W2118 had traded the
> checked status for the unchecked one for symmetry alone, with no change in
> the underlying facts. **A status is not a label for how settled a decision
> feels; it selects which checks run.** Neither status reddens a run, so a
> green result could never have distinguished them -- which is why this went
> three rounds. Each reason also lost an unenumerated count of how many
> rejection codes the ports' loops cannot reach: it was named nowhere, the
> ports' own text contradicts it for at least `hook_body_empty`, and an
> unenumerated count is unfalsifiable by construction. The transport grounds
> and the reopen conditions, which were verified, remain.

## How to read this file

Every rule below is one H3 entry with the same seven parts in the same order:
an anchor comment, **Substance**, **Provenance**, **Defect trace**, **Port-side
anchor**, **Applicability** (a fenced JSON block), and **History**. An entry may
add entry-specific prose notes after those seven parts; they carry no
machine-readable content and no consumer reads them.

**The applicability blocks are the machine-readable interface.** A consumer
extracts every fenced `json` block in document order: the **first** is the port
registry, and **every block after it is one rule entry**. There are no optional
keys and no per-entry special cases — a consumer that needs an `if` for a
particular rule id has found a defect in this file, not in itself.

**Positional extraction is guarded, not trusted.** Every block is
self-identifying — the registry by its `canon_schema_version` key, every entry by
its `id` key — and **a consumer MUST validate that discriminator rather than
relying on position alone.** Correspondingly, **no `json`-tagged fence may appear
in this file except the registry and the entries**: an illustrative JSON example
inside an entry's prose would silently become a phantom rule and shift the index
of every block after it. Illustrate with a table, prose, or a fence tagged as
something other than `json`. The two halves cover each other — the prohibition
keeps the file honest, the discriminator check means a consumer survives it being
broken.

**`applies_to` is normative, not observational.** It records what a port *must*
carry, never what it currently *does* carry. A port failing an entry is what the
drift check exists to report; it is never grounds for editing that port's status
to `not_applicable` to make the report green.

**Closed vocabularies.** A canon that requires ports to close their vocabularies
must close its own. Entry `status` is `active` | `superseded`; `provenance` is
`quoted` | `synthesized-from-shipped-fixes`; `check` is `anchor` | `property`;
port `status` is `required` | `not_applicable` | `deferred`. **`variant` is
closed at `""` (no divergence), `four-section-keys`, `five-section-keys`, and
`lib-matrix`** — adding a value means adding it here, in the same edit, with the
entry's Substance explaining it.

**`variant` is a property of a rule in a port, not of the port.** The same port
legitimately carries different `variant` values on different entries, because it
answers "how does *this rule* land differently here" — `stride-copilot-lite` is
`four-section-keys` on `verdict-note` and `lib-matrix` on `row-precedence`, and
both are correct. **Do not read a port's structure out of one entry's `variant`,
and do not try to make them agree across entries.**

### The anchor

Each entry declares an anchor that ports embed beside their own voicing of the
rule. It is an HTML comment containing the word *canon*, immediately followed by
a colon, then the entry's `id`, a space, and `v` followed by the version integer
— exactly as written on the line under each H3 heading below.

The JSON carries `id` and `version` as separate keys and **never** a composed
anchor string. The anchor is derivable from those two keys, so an anchor that
disagrees with its own entry is structurally impossible, and the count of anchor
comments in this file stays equal to the number of entries.

### The port registry

`dir` is a directory name relative to the **parent** of this repository's root,
not to this repository. The canon lives in `stride/`, which cannot see its
sibling ports from the inside; a consumer resolving `dir` against the stride repo
root will find nothing and wrongly report every port missing.

**`dir` is one path segment, and a consumer must enforce that.** It matches
`^[A-Za-z0-9._-]+$` — no path separator, no `..` segment, no leading `/`. A
consumer MUST reject an entry whose `dir` violates that shape, and MUST resolve
it as exactly one level above this repository's root and never deeper. The
constraint is stated because the instruction above sends a consumer *outside*
its own repository to find each port: an implementer who resolves `dir` by naive
string concatenation, against a registry someone later edits, would read paths
the canon never intended to name. Stating the field's lexical shape closes that
without costing the no-special-cases promise — it is one check on every entry,
not a rule per entry.

**On "five ports".** The goal text that commissioned this file says the canon
covers "the five ports that exist today". That five is the five **non-Claude
runtime** ports — codex, copilot, gemini, opencode, pi. It does not count the
`stride` source itself or the two lite variants, all of which exist and all of
which owe these rules. The registry therefore names **nine** ports explicitly
rather than relying on "five" as an integer, which is what the acceptance
criterion asks for: the matrix names the ports it covers.

**`stride-opencode-lite` was in the registry and out of scope, and is now in
scope.** While G403 was unshipped its repository was unscaffolded, so it carried
`"exists": false` and every entry gave it `"status": "deferred"`. It was recorded
present-with-a-status rather than omitted, so that the day G403 shipped it would
become in scope by flipping fields rather than by reworking the matrix or any
anchor audit that had read it — and that is exactly how the transition was
performed, in D291, once the port shipped at `v0.1.0`. Omitting it silently would
have made "not yet built" indistinguishable from "never considered"; keeping the
row is also what made the staleness visible, because a deferred row that outlives
its reason is a row someone can find.

```json
{
  "canon_schema_version": 1,
  "ports": [
    {"id": "stride",              "family": "claude",   "dir": "stride",              "exists": true,  "note": "Source of record; every other port is shaped from it."},
    {"id": "stride-codex",        "family": "codex",    "dir": "stride-codex",        "exists": true,  "note": "Full port."},
    {"id": "stride-copilot",      "family": "copilot",  "dir": "stride-copilot",      "exists": true,  "note": "Full port."},
    {"id": "stride-copilot-lite", "family": "copilot",  "dir": "stride-copilot-lite", "exists": true,  "note": "Lite variant; carries its decision matrix in lib/select_workflow_branch.md, not skills/."},
    {"id": "stride-gemini",       "family": "gemini",   "dir": "stride-gemini",       "exists": true,  "note": "Full port."},
    {"id": "stride-lite",         "family": "claude",   "dir": "stride-lite",         "exists": true,  "note": "Lite variant; carries its decision matrix in lib/select_workflow_branch.md, not skills/."},
    {"id": "stride-opencode",     "family": "opencode", "dir": "stride-opencode",     "exists": true,  "note": "Full port."},
    {"id": "stride-pi",           "family": "pi",       "dir": "stride-pi",           "exists": true,  "note": "Full port. Its reviewer agent is nested at extensions/subagent-dispatch/agents/stride-task-reviewer.md, not at a top-level agents/ directory; skills/stride-workflow/SKILL.md carries only a fallback self-review checklist for when custom agents are unavailable."},
    {"id": "stride-opencode-lite","family": "opencode", "dir": "stride-opencode-lite","exists": true,  "note": "Lite variant. Deferred on every entry while G403 was unshipped; scaffolded and tagged v0.1.0, and brought into scope by D291. Unlike the other lite variants it carries its decision matrix in skills/stride-opencode-lite-workflow/SKILL.md, not lib/, so it takes the unqualified variant on the matrix entries."}
  ]
}
```

**The first drift run was red in every anchor cell, and that was expected.** No
port carried any anchor for any rule at the time: the anchor contract is
introduced by this file, so it necessarily postdated every port. With five
entries against the ports then in scope, every non-deferred cell reported MISSING
on that first run, including entries whose rule the port already carried in
substance (`verdict-note` was the clearest case: D240 ported it fleet-wide, and
it still reported MISSING everywhere until the anchors were placed). That first
report was a work list, not a verdict on the fleet or on the checker, and it has
since been worked off — **do not read the passage above as current fleet
state.** The live run is the only authority on that; take the tally from
`scripts/check-port-canon.sh`, never from a sentence in this file. **The correct
response to a MISSING cell is to place the anchor, never to edit `applies_to` to
make the report green** — which this file forbids twice, and means both times.

**Anchors are checked per port directory, not per file.** Ports keep these rules
in structurally different places — full ports in `skills/stride-workflow/` and
`skills/stride-subagent-workflow/`; `stride-copilot-lite` and `stride-lite` in
`lib/select_workflow_branch.md`; `stride-opencode-lite` in
`skills/stride-opencode-lite-workflow/`, so "lite variant" does **not** imply
`lib/`; and `stride-pi` splitting them — three at the ordinary
`skills/stride-workflow/` path, but its reviewer anchor nested under
`extensions/subagent-dispatch/agents/`, because it ships no top-level `agents/`
directory. A check that expects a fixed path finds nothing in several of the nine
and reports false misses — which is why the checker searches the port directory
instead of a path, and why this passage names shapes rather than a count. Take
the actual anchor sites from a live run, which prints the file and line it
matched for every cell.

## Rules

### 1. A failed section verdict must carry a substantive note — `verdict-note`

<!-- canon:verdict-note v1 -->

**Substance.** When a reviewer emits a section verdict of `failed` — on
`testing_strategy`, `patterns`, `pitfalls`, `security_considerations`, or
`behaviour_test_matrix` — the accompanying `note` is REQUIRED and must name the
specific violation or gap in at least 20 non-whitespace characters. A
placeholder, a stub, a `TODO`, an empty string, or a bare restatement of the
status is invalid output. Paired with it is the consistency rule: a `failed`
verdict must also be backed by at least one `issues[]` entry of the matching
category. Having nothing substantive to write in the note is a signal that the
verdict itself is wrong, not that the note is optional — but that never licenses
downgrading a verdict that IS backed by an issue.

**Provenance.** Quoted. The rule is stated normatively at
`stride/agents/task-reviewer.md` under "Verdict-note rule (anti-placeholder)"
and "Consistency rule"; that file remains the source.

**Defect trace.** D222 (the placeholder note observed in the wild), D231 (the
server began rejecting note-less failed verdicts unconditionally, so this stopped
being advisory), D240 (ported across the fleet, establishing that ports voice it
differently).

**Port-side anchor.** Beside the port's own statement of the failed-verdict note
requirement, wherever its reviewer contract or self-review checklist defines
section verdicts.

**Applicability.** `variant` records a genuine structural difference in how many
section verdicts the port's prompts enumerate — not a difference in the rule.
The lite variants have no `behaviour_test_matrix` anywhere in their trees, so
their reviewers list four section keys; the rule binds all four identically.
`stride-pi` is also `four-section-keys`: its reviewer agent enumerates four
section tiles and carries no `behaviour_test_matrix` key, even though the port's
fallback self-review checklist mentions the field. That divergence from the
source's five is real and is recorded here rather than smoothed over — see the
`reason` on its row for where the rule actually lives in that port.

```json
{
  "id": "verdict-note",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["D222", "D231", "D240"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's failed-verdict note requirement in its reviewer contract or self-review checklist.",
  "applies_to": [
    {"port": "stride",              "status": "required",       "variant": "five-section-keys",             "reason": ""},
    {"port": "stride-codex",        "status": "required",       "variant": "five-section-keys",             "reason": ""},
    {"port": "stride-copilot",      "status": "required",       "variant": "five-section-keys",             "reason": ""},
    {"port": "stride-copilot-lite", "status": "required",       "variant": "four-section-keys",             "reason": "No behaviour_test_matrix anywhere in the tree, so the reviewer enumerates four section verdicts."},
    {"port": "stride-gemini",       "status": "required",       "variant": "five-section-keys",             "reason": ""},
    {"port": "stride-lite",         "status": "required",       "variant": "four-section-keys",             "reason": "No behaviour_test_matrix anywhere in the tree, so the reviewer enumerates four section verdicts."},
    {"port": "stride-opencode",     "status": "required",       "variant": "five-section-keys",             "reason": ""},
    {"port": "stride-pi",           "status": "required",       "variant": "four-section-keys",             "reason": "Reviewer agent is nested at extensions/subagent-dispatch/agents/stride-task-reviewer.md, not a top-level agents/; it enumerates four section tiles and carries no behaviour_test_matrix key."},
    {"port": "stride-opencode-lite","status": "required",       "variant": "four-section-keys",             "reason": "No behaviour_test_matrix anywhere in the tree, so the reviewer enumerates four section verdicts."}
  ]
}
```

**History.** v1 — seeded from D222/D231/D240.

### 2. The decision matrix is the sole decision point — `decision-matrix-authority`

<!-- canon:decision-matrix-authority v1 -->

**Substance.** The Step 3 decision matrix is the SOLE decision point for every
column it carries — Decompose, Explore, Plan, Review, and Isolate. No prose,
section, flowchart, or quick-reference card anywhere in a port may state a
second, separately-satisfiable condition for any of those columns; where such
text exists it describes what the matrix already decided and defers to it, and
where it appears to give an independent trigger, **the matrix wins**. A port that
mirrors the matrix (typically in its subagent-workflow skill) must agree with it
row for row, and the Step 3 matrix is authoritative where they diverge.

**Provenance.** Quoted. Stated normatively in
`stride/skills/stride-workflow/SKILL.md` immediately below the Step 3 decision
matrix; that file remains the source.

**Defect trace.** D221 (two independently-satisfiable triggers for the same
column, which corrupted the telemetry that reads them), D232 (the same defect
recurring in a second column).

**Port-side anchor.** Beside the port's Step 3 decision matrix, next to its own
statement of the sole-decision-point rule.

**Applicability.** Required everywhere, the lite variants included: each carries
a decision matrix of its own, so a competing trigger can arise there exactly as it
can in a full port. Where that matrix lives differs — `stride-copilot-lite` and
`stride-lite` keep it in `lib/select_workflow_branch.md`, while
`stride-opencode-lite` keeps it in `skills/stride-opencode-lite-workflow/` — which
is why the two carry the `lib-matrix` variant on their rows below and the third
does not.

```json
{
  "id": "decision-matrix-authority",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["D221", "D232"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's decision matrix, wherever that matrix lives in the port's tree.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "lib-matrix", "reason": "Matrix lives in lib/select_workflow_branch.md rather than skills/stride-workflow/."},
    {"port": "stride-gemini",       "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "lib-matrix", "reason": "Matrix lives in lib/select_workflow_branch.md rather than skills/stride-workflow/."},
    {"port": "stride-opencode",     "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "",           "reason": "Carries its decision matrix in skills/stride-opencode-lite-workflow/SKILL.md rather than lib/select_workflow_branch.md as the other lite variants do, so it takes the unqualified variant rather than lib-matrix."}
  ]
}
```

**History.** v1 — seeded from D221/D232.

### 3. Decision-matrix row precedence and the complexity fallback — `row-precedence`

<!-- canon:row-precedence v1 -->

**Substance.** More than one matrix row can match a task, so rows are resolved
**top-down in a fixed order**, and exactly one row survives for every task:

1. **Branch A first** — goal type, large-and-undecomposed, or a 25+ hour
   estimate routes to decomposition, and no other row applies.
2. **Then `small, 0-1 key_files`, whatever the task's type.** This row is an
   economics floor, not a statement about work kind: a one-file change is a
   one-file change whether it is labelled `work` or `defect`.
3. **Then `Defect type`,** for any remaining defect — it outranks the complexity
   rows because the row exists to say something about defects specifically. Its
   `Skip (unless large)` resolves as: a **large** defect gets `Plan = YES`, every
   other defect gets `Plan = Skip`.
4. **Then the complexity row** — `small, 2+ key_files`, `medium`, or `large`.
5. **Then the fallback row, and only then.**

The fallback row is `Complexity absent or unrecognised`, and it fires **only**
when `complexity` is missing or is not one of the three known values — it is a
fallback, never a tiebreaker. Its behaviour is to run everything: Decompose Skip,
Explore YES, Plan YES, Review YES, Isolate YES.

Both halves are load-bearing. Without the order, a **medium defect** matches both
`medium (any)` and `Defect type` with conflicting answers, and a **small
0-1-key_files defect** matches two rows that disagree about whether exploration
and review run at all. Without the fallback row, a task with missing or unknown
complexity matches **zero** rows and the outcome is undefined. Step 2's placement
above step 3 is deliberate: putting the type row first would flip Explore, Review
and Isolate to YES for every small one-file defect.

**Provenance.** Quoted. Stated normatively under "Row precedence" in
`stride/skills/stride-workflow/SKILL.md`, whose Step 3 matrix carries the
`| Complexity absent or unrecognised | Skip | YES | YES | YES | YES |` row.

**Defect trace.** D253 (the rule is enforced in the source and absent from every
port). D221 and D232 are its lineage — this is the same ambiguity those defects
addressed, relocated from the prose *around* the matrix to the rows *inside* it.

**Port-side anchor.** Beside the port's Step 3 decision matrix, next to its own
statement of the precedence order — wherever that normative statement lives,
which is the workflow skill in most ports, the subagent-workflow skill where
that is the matrix rather than a mirror, and the helper in the lib-matrix
ports. Where a port restates the matrix a second time, whether in a
subagent-workflow mirror or a derived table in its workflow skill, that
restatement carries no anchor. One anchor per port directory.

**Applicability.** Required everywhere. **This entry reported MISSING for every
port on the drift check's first run**, and it is worth keeping why on the record,
because the two halves of that sentence rested on different facts: the **rule**
was present in exactly one of the nine ports — `stride`, the source, which
carries the `Complexity absent or unrecognised` row and the precedence list that
this entry quotes — and absent from the others that existed. The **anchor** was
present in none of them, `stride` included. `check: "anchor"` tests the anchor,
so every port reported MISSING on that run, and `stride` reported MISSING while
carrying the rule. That was never a reason to soften the entry: the rule IS
enforced canonically in the source, and the ports are what drifted. The anchors
have since been placed across the fleet; consult a live run for which cells are
outstanding today.

**Delivery note (historical).** D253 would have hand-ported this rule to ten
tables across the port repositories then in scope — each port's Step 3 matrix plus
its subagent-workflow mirror. It was seeded here instead and delivered by the sync
task, so those tables were edited once rather than twice. The anchors have since
landed; whether D253 itself is recorded closed is a board question, not one this
file can answer — check the board rather than reading closure out of this note.

```json
{
  "id": "row-precedence",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["D253", "D221", "D232"],
  "check": "anchor",
  "check_hint": "One anchor per port directory, beside the port's normative matrix. Any second restatement of it carries no anchor.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "lib-matrix", "reason": "Matrix lives in lib/select_workflow_branch.md rather than skills/stride-workflow/. No table in this port carries a Decompose or an Isolate column, and the matrix is restated, unanchored, in the workflow skill and the README."},
    {"port": "stride-gemini",       "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "lib-matrix", "reason": "Matrix lives in lib/select_workflow_branch.md rather than skills/stride-workflow/. No table in this port carries a Decompose or an Isolate column, and the matrix is restated, unanchored, in the workflow skill and the README."},
    {"port": "stride-opencode",     "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "",           "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "",           "reason": "No subagent-workflow mirror exists in this port, so the rule has a single statement site rather than two. Its matrix carries three outcome columns, not five: there is no Decompose column and no Isolate column, so the precedence order resolves over Explore, Plan and Review alone. It also carries no separate defect row: every task file gets a complexity value from create-decomposer, so a defect follows its complexity row like any other task."}
  ]
}
```

**History.** v1 — seeded from D253, carrying the lineage of D221/D232.

### 4. The `reason_code` skip vocabulary is six closed values — `reason-code-vocabulary`

<!-- canon:reason-code-vocabulary v1 -->

**Substance.** A `workflow_steps` entry with `dispatched: false` may carry a
`reason_code` alongside its prose `reason` — **alongside, never instead of**: the
code is what the compliance dashboard aggregates, the prose is what a human
reads. The vocabulary is closed at six values; a code outside it is rejected with
a `422`, while omitting the key entirely is always valid.

| Code | Use when |
|---|---|
| `decision_matrix_skip` | The decision matrix says this task's row skips this step |
| `ran_inline` | The step's work was performed, but in the main loop rather than by a dispatched subagent |
| `hook_body_empty` | The `.stride.md` section body is empty, so the hook is a no-op |
| `subsumed_by_task_spec` | The task specification already settled what this step would have decided |
| `folded_into_prior_step` | An earlier step already produced this step's output |
| `matrix_deviation` | The matrix called for this step and it was deliberately not run |

`matrix_deviation` is the one value that records **non-compliance**, and that is
why it exists: a step the matrix called for and that did not run must be reported
with that code, never dressed up as `decision_matrix_skip`.

**Provenance.** Quoted. Stated normatively under "Picking a `reason_code`" in
`stride/skills/stride-workflow/SKILL.md`. The vocabulary was derived by
classifying the skip reasons actually persisted on the production board, which is
the D239 style this canon follows: entries come from what shipped, not from
speculation.

**Defect trace.** D239.

**Port-side anchor.** Beside the port's own `reason_code` table or list, wherever
it documents `workflow_steps` skips.

**Applicability.** Required wherever a port emits `workflow_steps`. Read the
`applies_to` rows below for who that is today rather than taking a count from this
sentence. **`stride-lite` and `stride-opencode-lite` state the same structural
fact about themselves** and are both recorded `not_applicable` with those
grounds as their reason: neither emits a `workflow_steps` object and neither has
a completion endpoint, so a closed set of rejection codes has nothing to reject
against. Both rows are the one sanctioned shape of a narrowed cell — a
structural fact about the port, recorded with its reason — and not the
forbidden move of narrowing applicability to green a report. That sentence is
this file's definition of `not_applicable`, which is why the rows now carry it:
**D302** found them recorded `deferred`, a status the definitions reserve for a
port not yet in scope and the only one the checker excludes from every check,
so the two cells were being defended in the vocabulary of one status while
recorded under another. Each reason also lost a clause it could not support —
a count of how many of the six codes the ports' loops cannot reach, which was
enumerated nowhere and which the ports' own text contradicts for at least
`hook_body_empty`. What survives is what was verified: the transport grounds,
and the reopen condition. On the first run
only the source carried the vocabulary; consult a live run for which cells are
outstanding today.

```json
{
  "id": "reason-code-vocabulary",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["D239"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's reason_code table, wherever it documents workflow_steps skips.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "not_applicable", "variant": "", "reason": "Emits no workflow_steps object and has no completion endpoint, so the closed six-value set has nothing to reject against. The port records these same grounds itself in skills/stride-lite-workflow/SKILL.md. Reopen if a completion API and a workflow_steps payload ever land there."},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "Emits no workflow_steps object and has no completion endpoint, so the closed six-value set has nothing to reject against. The port records these same grounds itself in skills/stride-opencode-lite-workflow/SKILL.md. Reopen if a completion API and a workflow_steps payload ever land there."}
  ]
}
```

**History.** v1 — seeded from D239.

### 5. A nested fence is legitimate only when the outer one is wider — `fence-nesting`

<!-- canon:fence-nesting v1 -->

**Substance.** Where a markdown file in a port embeds one fenced code block
inside another — a prompt quoting a JSON payload, a skill quoting a hook body —
the **outer fence must be strictly wider** than every fence nested inside it. A
fence of the *same* width as the block it sits in terminates that block early,
so the remainder of the file renders as prose and the agent reading it silently
loses the rest of the instruction.

**The rule is about both fence characters, not just backticks.** CommonMark
treats backtick and tilde fences alike, and **a closer must use the same
character as its opener — so a backtick fence never closes a tilde fence.** A
check that walks only backticks passes the identical defect written with tildes,
which is why the shipped walker covers both.

Two consequences follow, and both are the point of the rule:

- **Counting or balancing fences cannot detect this.** The defective file that
  produced D217 carried six fence lines that balanced perfectly while pairing
  wrongly; a balance check reports it clean. A check must walk fences the way a
  renderer does, and report two distinct defects: an opener that reaches
  end-of-file unclosed, and a fence of the same width as its enclosing block that
  carries an info string.
- **The fix is to widen the outer fence, not to narrow the inner one.** Both
  shipped fixes did exactly that.

**Provenance.** **Synthesized from shipped fixes — not quoted.** No *normative*
statement of this rule exists in any port's skill or agent contract; it survives
only as narrative in the D217 changelog entry at `stride-lite/CHANGELOG.md`, and
as executable logic in that port's `test/smoke.sh`. Neither binds another port,
and neither is where a maintainer would look. The substance above is authored
here, derived from that narrative, from the walker's own comments, and from the
two fixes named below. This entry is disclosed
as authored rather than presented as a citation, but it is the opposite of
speculative: it is the rule two independent defects were fixed by applying, in
two different repositories, which is precisely the D239 standard this canon
follows.

**Defect trace.** Two defects, and their shipped work took **different shapes** —
worth stating exactly, because this entry has no normative source to fall back on
and its citations are its whole evidentiary basis.

- **D243** — `stride-copilot-lite` commit `6980f29`, "close the runaway fence in
  the reviewer prompt with a four-backtick wrapper". This one *is* a fence
  widening, and it is the direct instance of the rule.
- **D217** — `stride-lite` commit `2af0ff1`, "agents/task-reviewer.md nests a
  3-backtick json fence inside a 3-backtick markdown fence". **This commit
  contains no fence edit**, and says so in its own message: the widening had
  already landed incidentally under W2016 (`9055147`). What `2af0ff1` shipped is
  the **check** — `fence_defect()` in `stride-lite/test/smoke.sh`, a
  renderer-faithful fence walker, plus the changelog entry that states the rule
  directly: *a nested fence is legitimate only when the outer one is wider*.

**That walker is the reference implementation of this entry's property check**,
and it is the artifact to read before writing another one — it is still the only
one in the fleet, and only a minority of the nine ports carry a `test/smoke.sh`
at all. Enumerate that minority from the tree rather than from this sentence: it
grew by one when `stride-opencode-lite` came into scope, and a count written here
goes stale the next time a port gains a suite.

**Port-side anchor.** None. This is a prohibition on file structure, not a rule
with a host paragraph to sit beside, so there is nowhere in a port for an anchor
to live.

**Applicability.** Required everywhere, and checked as a **property** rather than
an anchor. `check: "property"` is data the consumer switches on — the key set is
identical to every other entry, so this is not a format special case. The
property is byte-verifiable across a port's whole markdown tree, which is a
stronger check than an anchor's presence, not a weaker one.

**A note on this file's own examples.** This entry deliberately states the rule
in prose instead of demonstrating it with a worked nested-fence example. A
demonstration would have to contain the defective shape, and the canon must not
ship a file that trips its own rule.

```json
{
  "id": "fence-nesting",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["D243", "D217"],
  "check": "property",
  "check_hint": "Walk every fenced block in the port's markdown as a renderer would, in BOTH fence characters: a closer must use the same character as its opener, so a backtick fence never closes a tilde fence. Report an opener that reaches EOF unclosed, and any fence of the same width as its enclosing block that carries an info string. Do not count or balance fences; both report the D217 shape clean. Reference implementation: fence_defect() in stride-lite/test/smoke.sh.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "", "reason": ""}
  ]
}
```

**History.** v1 — authored from the D243 and D217 fixes.

### 6. Blocking a session end is a per-runtime capability, and only a stdout decision is portable — `stop-hook-capability`

<!-- canon:stop-hook-capability v1 -->

**Substance.** A stop gate — a hook that refuses to let a session end while
claimable work remains — is not one surface with one spelling across the fleet.
Before wiring one, a port must settle three things about its runtime, and every
one of them differs: whether a session-end event exists that can refuse at all,
what value expresses the refusal, and what stops a refused stop from looping.
Each runtime sits in exactly one of three capability states:

- **Blocks** — a session-end event exists and the value it returns is honoured.
- **Observes only** — a session-end event exists, but nothing it returns can
  refuse.
- **No session-end event** — the runtime exposes no end-of-session surface at
  all.

The third state is not padding. A port whose runtime occupies it still gets a
row recording that there is no event, rather than being dropped from the list
and read later as an oversight. Take a runtime's state from the table below,
never from the presence of a gate somewhere else in the fleet.

| Runtime | State | Session-end event | How a refusal is expressed | Loop guard |
|---|---|---|---|---|
| Claude Code | Blocks | `Stop` | `{"decision":"block","reason":...}` on stdout, or exit 2. The shipped gate also carries the newer `hookSpecificOutput` spelling as sibling keys of that SAME object, never as a second document | Sends `stop_hook_active` on a Stop that re-fires after its own block, but that key sits outside the published schema, so the shipped gate reads it as a bonus and rests on its own persisted consecutive-block counter |
| Codex CLI | Blocks | `Stop` | `{"decision":"block","reason":...}` on stdout at exit 0, or exit 2 with the prompt on stderr | None supplied by the runtime; the handler must bound itself |
| Gemini CLI | Blocks | `AfterAgent` | `{"decision":"deny","reason":...}` on stdout at exit 0, and the reason is fed back to the agent as its next prompt | **None documented — no runaway cap** |
| Copilot | Blocks | `agentStop`, with the PascalCase alias `Stop` | `{"decision":"block","reason":...}` on stdout at exit 0 | Caps at eight consecutive blocks |
| Pi | Observes only | `turn_end`, `agent_end` | Nothing. `tool_call` is the only surface whose return value refuses, and a tool call is not a session end | n/a |
| OpenCode | Observes only | `session.idle` | Nothing. The event hook that sees it is invoked with void and is never awaited, so a throw is swallowed by construction | n/a |

**Exit 2 is not portable, and Copilot is where that bites.** On `agentStop`,
exit 2 is a *warning* only: the runtime reads the hook as having complained, not
as having refused, and the session ends anyway — so a gate that expresses its
refusal solely through exit 2 **silently no-ops there**, with no error, no trace,
and nothing to distinguish it from a gate that correctly found no work to hold
the session open for. Gemini is a third case again: its `deny` reason returns as
the agent's next prompt, which is a retry rather than a hard stop. So
"blocks on exit 2" is true of Claude Code and Codex, a retry on Gemini, and
nothing at all on Copilot. It is not a rule, and writing it as one is how a
ported gate disappears.

**Codex adds three conditions of its own**, each of which fails quietly rather
than loudly. The handler must be declared `async: false`; an async handler runs
and then has its control effect discarded. Hook definitions are trust-hash
pinned, so every edit to one needs re-approval before it takes effect again. And
a `block` whose `reason` is blank degrades to a FAILURE rather than a block.

**The portable shape follows from the matrix, and it is what a port owes.** Emit
the runtime's own JSON decision on **stdout at exit 0**; never rely on exit 2 to
carry the refusal; give the decision a non-empty `reason`; and **self-limit** —
bound the consecutive refusals in the gate's own state rather than trusting the
runtime to, honouring a runtime-supplied re-fire flag where one exists but never
depending on it. That shape is correct on every runtime that can block, and
inert on every runtime that cannot.

**Provenance.** Synthesized from shipped fixes, not quoted. No port states this
matrix normatively. It was established by reading each runtime's published hook
contract against the behaviour of the one gate that has shipped,
`stride/hooks/stride-stop-gate.sh` and its PowerShell twin, whose bounded block
budget and defensive re-fire read are the two self-limiting requirements above
arrived at independently. The substance is authored here and disclosed as
authored.

**Defect trace.** D238, which forced the stdout half of the portable shape: the
shipped gate had emitted two concatenated JSON documents, a strict parse rejected
the pair, and the fix was that a refusal must be ONE document on stdout. The
capability matrix itself has no shipped defect behind it, and that is recorded
rather than papered over — it was assembled under goal G420 by reading each
runtime's hook contract *before* the ports were built, precisely so the defect it
predicts does not have to ship first. That is a departure from this file's own
admission rule, stated here so a reader can weigh the entry accordingly: every
mechanism claim above is checkable against its runtime's published hook contract,
and against the shipped gate for the one runtime already wired. Be precise
about which that is: the Claude Code row is corroborated in this repository, by
`stride/hooks/stride-stop-gate.sh`. **Every other row was read from that
runtime's published hook documentation and has no in-repo corroboration** — no
port carries these event names — so a port task must re-verify its own row
against its runtime's current documentation before wiring a gate, rather than
treating the row as settled because it is written here.

**Port-side anchor.** Beside the port's own statement of how its runtime ends a
session — the hook-surface or stop-gate section of its markdown, wherever it
records how a stop is refused. The anchor scan reads markdown only, so an
anchor placed in a hook script is not seen. A port recorded `not_applicable`
below owes no anchor at all, so its own statement of why its runtime cannot
refuse a stop is a courtesy to a reader and is not something the drift check
verifies.

**Applicability.** Required of every port whose runtime can refuse a session end;
read the `applies_to` rows below for which ports those are rather than taking it
from this sentence. What a `required` cell asks for is an anchor beside the
port's own statement of how its runtime ends a session; the `anchor` check finds
that comment and reads no further, so an `ok` cell certifies that the port has
stated its position and never that a gate is wired. **Three shapes satisfy it.**
A port that has wired a gate records how a stop is refused. A port that has not
wired one *yet* is `required` and reports MISSING until it carries that
statement — `applies_to` records what a port must carry, never what it currently
carries, and the MISSING cells this entry opens are its work list. **And a port
whose runtime can refuse but which ships no gate deliberately owes the same
statement, saying why none is wired here:** `stride-lite` and
`stride-copilot-lite` are that case. Both runtimes honour a stop decision, so
neither is `not_applicable`; both render task markdown and call no API, so the
condition a gate refuses on — a finished task with claimable work still queued —
has no signal to read. Each records that beside its anchor, and each cell reads
`ok` on the strength of the statement. **`stride-pi`, `stride-opencode` and
`stride-opencode-lite` are recorded `not_applicable`, with their grounds as their
reason:** their runtimes observe a session end but cannot refuse one, so there is
no refusal for the rule to govern. Those rows are the sanctioned shape of a
narrowed cell — a structural fact about the port, recorded with its reason and
its reopen condition — and the fact they record is the one a reader most needs,
because it is why a gate present elsewhere in the fleet will never appear there.

```json
{
  "id": "stop-hook-capability",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["D238"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own statement of how its runtime ends a session, wherever its markdown records how a stop is refused or why the runtime cannot refuse one. The anchor scan reads markdown only, so an anchor placed in a hook script is not found.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode",     "status": "not_applicable", "variant": "", "reason": "OpenCode observes a session end but cannot refuse one. The event hook that sees session.idle is invoked with void and is never awaited, so a throw is swallowed by construction, and tool.execute.before is the only interceptor whose return value refuses, which is not a session end. There is no refusal for the rule to govern. Reopen if OpenCode gains an awaited session-end hook whose decision the runtime reads."},
    {"port": "stride-pi",           "status": "not_applicable", "variant": "", "reason": "Pi observes a session end but cannot refuse one. turn_end and agent_end are observe-only, and tool_call is the only event whose return value refuses, which is not a session end. There is no refusal for the rule to govern. Reopen if Pi gains a session-end event whose decision the runtime reads."},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "OpenCode observes a session end but cannot refuse one. The event hook that sees session.idle is invoked with void and is never awaited, so a throw is swallowed by construction, and tool.execute.before is the only interceptor whose return value refuses, which is not a session end. There is no refusal for the rule to govern. Reopen if OpenCode gains an awaited session-end hook whose decision the runtime reads."}
  ]
}
```

**History.** v1 — authored from the G420 stop-gate porting research, with the
stdout-document requirement inherited from the D238 fix. D308 amended the
Applicability paragraph to name the capable-but-ungated case and to disclose what
the `anchor` check can certify, **deliberately without a version bump**. The
Versioning rule's own test settles it: editorial rewording does not bump the
version, and a port carrying this rule correctly before the edit still carries it
correctly after — all six anchor-bearing ports were read, four documenting a
wired gate and two a deliberate non-gate, and none needs an edit. The supporting
facts agree: `check`, `check_hint` and every `applies_to` row are unchanged
(the JSON block hashes byte-identical either side of the change), the two cells the case
describes (`stride-lite`, `stride-copilot-lite`) read `ok` both before and after,
and the amended sentences correct a description of what MISSING tracks rather
than move the rule underneath it. A bump would have marked all six shipped port
anchors stale — `stride`, `stride-codex`, `stride-copilot`, `stride-copilot-lite`,
`stride-gemini` and `stride-lite` — and owed seven edits counting this file's own,
for no change in what any port must carry.

### 7. Two review rounds is the ceiling, and round two must be earned — `review-round-cap`

<!-- canon:review-round-cap v2 -->

**Substance.** A port's review phase must terminate by construction rather than
by the reviewer running out of things to say. Two rounds is the ceiling, and
round two is **earned, not automatic**: it runs only when round one's fixes
edited a code path — a path that is neither documentation nor a test and whose
change is not comment-only, decided by path and changed-line shape rather than
by judgement — or round one reported a `critical`, or a `category: "security"`
finding at any severity. Without a trigger every fixed finding is **recorded,
not re-reviewed**, by severity, category and `file:line` in both
`completion_notes` and `completion_summary`, and round one's result is
submitted. A **round** is a dispatch that produced a parsed review block; a crashed or
unparsable dispatch is re-dispatched and consumes no round, which is why the
round counter and the per-dispatch filename counter are deliberately different
numbers. Round two receives the **full** diff — the cap scopes the second
round's *mission*, never its *evidence* — and still emits every section verdict,
the full `acceptance_criteria` array and `project_checks`. After round two,
remaining `important` and `minor` findings are **recorded, not fixed**, by
severity, category and `file:line` in both `completion_notes` and one line of
`completion_summary`. Two carve-outs bound the cap in opposite directions and
both are part of the rule: a `critical` finding is **exempt and always blocks**
— fix it and dispatch a further scoped round, or stop without completing rather
than record it — and a finding of `category: "security"` is **never** merely
recorded at any severity: it is **fixed or escalated instead**, which is the
disposition the prohibition exists to compel and binds exactly as tightly.

**Provenance.** Quoted. The rule is stated normatively at
`stride/skills/stride-workflow/SKILL.md`, in the paragraph beginning "Two review
rounds is the ceiling" in Step 5 and in the `REVIEW_BLOCK_PATH` bullet above it;
that file remains the source, and the round counter's own shape, write and
recount — and, from v2, the fix-path classifier behind `FIX_CODE_PATHS` — live in
`stride/skills/stride-workflow/review-block-extraction.md`. The governed text,
verbatim:

> **Two review rounds is the ceiling, and round two must be earned.** A round is a dispatch that produced a `$MERGED` file; a crashed or unparsable dispatch is re-dispatched and consumes no round.

> **Round two has three triggers:** round one's fixes edited a code path (`FIX_CODE_PATHS` not `0` — a path that is not documentation, a test, or a comment-only change; the classifier is in [review-block-extraction.md](review-block-extraction.md)), or round one reported a `critical`, or a `category: "security"` issue at any severity. **Without one, every fixed finding is recorded, not re-reviewed**, and you submit round one's result — so a fix confined to docs, comments, the changelog or test wording never buys round two.

> **After round two, remaining `important` and `minor` findings are RECORDED, not fixed — never a `category: "security"` issue, fixed or escalated at any severity, `important` being the reviewer's default for one.**

> **`critical` is exempt from the cap and always blocks:** fix it and dispatch a further round scoped to that finding; where you cannot, stop without completing (`review_blocked`, `failure.kind: "review_escalation"`) rather than recording it.

> **`<N>` is not the round counter.** It counts dispatches, so a crashed one consumes a path but not a round; the cap below counts rounds, recorded in `.stride/.review-rounds-<IDENTIFIER>.json` — an identifier and an integer, never review content.

**Defect trace.** W2128, which shipped the cap, and whose own review rounds are
the evidence for it — the changelog entry records that an uncapped loop "does not
converge — a reviewer asked to review always finds something", and that round
two, the cap's first real exercise, found five further defects with a split
disposition. **No `D` identifier exists for this rule**, and none is invented
here: it shipped as a work task whose defects were found and fixed in-task rather
than filed separately. That is a note about which id namespace carries the trace,
not a departure from this file's admission rule — the rule was forced by observed
behaviour that shipped, which is what that rule asks for. **v2 was forced by
W2252**: a nine-task session spent 19 reviewer dispatches, and its second rounds
verified fixes confined to documentation, comments and test wording — wording,
not defects — so round two now has to be earned by a code-path fix, a
`critical` or a security finding.

**Port-side anchor.** Beside the port's own statement of the review-round
ceiling, wherever its workflow or lifecycle markdown bounds the re-review loop.
A port that has not yet adopted a cap has no host paragraph, so it owes the
anchor only when it adopts one — and reports MISSING until then, which is the
signal this entry exists to produce.

**Applicability.** Required of every port. Every port in the registry runs a
reviewer and a fix-then-re-review loop, so every port has a loop that can fail to
converge; none is narrowed. `variant` is empty throughout — the number of rounds
is not a per-port structural fact the way the section-key count is.

```json
{
  "id": "review-round-cap",
  "version": 2,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["W2128", "W2252"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's statement of the review-round ceiling, wherever its workflow markdown bounds the re-review loop. Not beside the per-dispatch filename counter, which is a different number.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "", "reason": ""}
  ]
}
```

**History.**

- v1 — seeded from W2128.
- v2 — W2252: round two needs a trigger (a code-path fix, a prior `critical`, or a
  prior security finding); without one, fixed findings are recorded, not
  re-reviewed. A port still on v1 runs a round two that v2 withholds, and reports
  STALE until it adopts the triggers.

### 8. A cosmetic finding changes disposition, never the finding — `cosmetic-finding-class`

<!-- canon:cosmetic-finding-class v1 -->

**Substance.** A reviewer's issue entries may carry an optional `cosmetic`
boolean marking a finding as presentational only, and a round whose findings are
**all** cosmetic buys no further review round. The flag is admissible only when
**both** gates hold: the finding's claim is correct, **and** the artifact it
points at asserts nothing that is itself false — so a false statement of fact is
never cosmetic however small it looks. The flag changes **disposition alone**:
never `severity`, never `category`, never `status`, and it never removes the
finding from `issues[]` or from the report. It is orthogonal to severity rather
than a fourth level of it — it sits only on a `minor`, and a `minor` may perfectly
well be substantive. Three conditions are refused **mechanically**, not
advisorily: a severity other than `minor`, a `category` of `"security"`, and a
non-boolean value. Two scope limits are part of the rule: the predicate reads
`issues[]` only, so an absent or empty array is **never** an all-cosmetic round
and a `changes_requested` status is honoured regardless; and the whole rule is
inapplicable — not satisfied — on a prose-fallback payload where no structured
block parsed.

**Provenance.** Quoted. The rule is stated normatively at
`stride/agents/task-reviewer.md`, in the four paragraphs beginning "`cosmetic` —
presentational only" under the `issues` field; that file owns the definition and
remains the source. `stride/skills/stride-workflow/SKILL.md` Step 5 carries the
orchestrator-side mirror and says so itself. The governed text, verbatim:

> **`cosmetic` — presentational only, and it changes disposition, never the finding.** Set it `true` only when **both** claims hold: the *finding's* claim is correct, **and** the *artifact* it points at asserts nothing that is itself false.

> **A false statement of fact is never cosmetic**, however small, and however much its subject resembles a count or a wording.

> **It is never a way to downgrade a real finding.** `cosmetic: true` on a finding whose claim is *substantive* — anything where the code or contract would behave differently, or a reader would be misled — is a **reviewer defect**, not a judgement call.

> **Three conditions are refused mechanically, not advisorily.** `cosmetic: true` is rejected when the severity is anything other than `minor` — which covers **`critical` and `important` alike** — when `category` is `"security"`, or when `cosmetic` is not a real boolean (no coercion: `1`, `"yes"` and `"true"` are all refused).

**Defect trace.** W2129, which added the `cosmetic` key to `issues[]` and bumped
the reviewer block's `schema_version` from `1.6` to `1.7` — the one change in
that release that added a field, and the bump is recorded in the schema field's
own note. The forcing observation is in the changelog: in the observed session "a
line-wrap fix and a word-count observation each contributed to a full re-review
round", which is the cost this class removes. **No `D` identifier exists for this
rule**, on the same terms as `review-round-cap` above: it shipped as a work task
whose defects were found and fixed in-task rather than filed separately.

**Port-side anchor.** Beside the port's own definition of the cosmetic class in
its reviewer contract — the paragraph that says what the flag means and what it
may not do — not beside the orchestrator-side mirror, which is a restatement. A
port whose reviewer block has no `cosmetic` key has no host paragraph and reports
MISSING until it adopts one.

**Applicability.** Required of every port. Every port in the registry ships a
reviewer that emits an issues array, so every one has somewhere for the class to
live and a re-review loop for it to spare; none is narrowed. The `schema_version`
value a port's block declares is voicing, not substance — a port is compliant when
it carries the class and its prohibitions, whatever version string it stamps.

```json
{
  "id": "cosmetic-finding-class",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["W2129"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's definition of the cosmetic class in its reviewer contract — what the flag means and what it may not do — not beside the orchestrator-side mirror of the all-cosmetic disposition.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "", "reason": ""}
  ]
}
```

**History.** v1 — seeded from W2129.

### 9. `dispatch_count` counts dispatches, and its six limits bound every reading of it — `dispatch-count-telemetry`

<!-- canon:dispatch-count-telemetry v1 -->

**Substance.** A `workflow_steps` entry with `dispatched: true` may carry an
optional integer `dispatch_count` recording how many times that step's subagent
was dispatched, so that the review phase's cost stops being invisible on the
completion record. Two things are constitutive of the rule rather than incidental
to it. First, **the unit is the dispatch, not the round** — a crashed
re-dispatch spent its tokens and so is counted, which is exactly what the round
counter excludes, so the key must never be filled from the round counter, and a
compliant count may legitimately exceed the two-round cap without breaching it.
Second, **the key travels with its limits**: it is a cost signal, not a ranking,
and a port that ships the key without also carrying the caveats has shipped a
number that will be over-read. Those limits, in substance: wall-clock is not
token cost and the two can disagree; `duration_ms` and `dispatch_count` measure
different populations, so one is never divided by the other; a review-skipped
task can incur real review-phase cost and record none of it; an omitted count is
ambiguous and must never be imputed; the count cannot separate a crashed
re-dispatch from a genuine extra round; and nothing validates the value on the
way in, so a consumer must guard it. Omitting the key stays valid, so an older
plugin completes as before — but a `1` that is known is stated, because a chosen
omission is indistinguishable from an unavoidable one.

**Provenance.** Quoted. The key is defined normatively at
`stride/skills/stride-workflow/SKILL.md` — the `dispatch_count` row of the
Per-Step Schema table and the writing rule in that section's Rules list — and its
limits at `stride/skills/stride-workflow/telemetry-cost.md`; those files remain
the source. The governed text, verbatim. The schema row's definition:

> How many times this step's subagent was **dispatched** — the cost unit, since a crashed dispatch still spent its tokens. **Counts dispatches, NOT rounds** (a crashed re-dispatch burns a filename but not a round), so never fill it from the round counter. Omitting it is always valid. **Read [telemetry-cost.md](telemetry-cost.md) before drawing any conclusion from it**

The writing rule:

> Add `dispatch_count` to a `dispatched: true` entry whenever you dispatched its subagent more than once. **Count dispatches, including one re-dispatched after a crash; do not fill it from the round counter, which deliberately excludes those.** Omitting it stays valid so an older plugin completes as before — but **state a `1` you know**: an omission you chose looks exactly like one a plugin could not avoid.

And the six limits, by their own lead sentences:

> **(1) Wall-clock is not token cost, and the two can disagree about which task was more expensive.**

> **(2) The two keys measure different populations, so do not divide one by the other.**

> **(3) A review-skipped task can have a real review-phase cost and record none of it.**

> **(4) An omitted `dispatch_count` is ambiguous, and readers must not impute.**

> **(5) It cannot separate a crashed re-dispatch from a genuine extra round.**

> **(6) Nothing validates the value on the way in, so a consumer must guard it.**

**Defect trace.** W2130, which added the key. The forcing observation is
recorded in the changelog: the review phase "ran to roughly 2.13 million subagent
tokens across four tasks and no completion record showed it", leaving the cost
invisible to the next reader. **No `D` identifier exists for this rule**, on the
same terms as the two entries above: it shipped as a work task whose defects were
found and fixed in-task rather than filed separately.

**Port-side anchor.** Beside the port's own documentation of the
`dispatch_count` key — its schema table or the writing rule in its telemetry
section, wherever the port tells an agent when to emit it. A port recorded
`not_applicable` below owes no anchor at all.

**Applicability.** Required of every port that emits a `workflow_steps` object.
**`stride-lite` and `stride-opencode-lite` are recorded `not_applicable`, with
their grounds as their reason:** neither emits a `workflow_steps` object nor has
a completion endpoint, so there is no entry for the key to sit on — a structural
fact about those ports, which each records in its own workflow skill, and the
same fact on which entry `reason-code-vocabulary` already narrows them. Note what
this row does **not** say: the seven `required` ports are not thereby compliant.
This entry is new and no port yet carries its anchor, so a run today reports
MISSING across all seven, and those cells are the work list.

```json
{
  "id": "dispatch-count-telemetry",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "quoted",
  "defects": ["W2130"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own documentation of the dispatch_count key — its workflow_steps schema table or the writing rule in its telemetry section. A port that emits no workflow_steps object is not_applicable and owes no anchor.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "not_applicable", "variant": "", "reason": "Emits no workflow_steps object at all, so there is no entry for the key to sit on and no completion payload to carry it. The port records these same structural grounds itself in skills/stride-lite-workflow/SKILL.md, and entry reason-code-vocabulary already narrows this port on the identical fact. Reopen if a completion API and a workflow_steps payload ever land there."},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "Emits no workflow_steps object at all, so there is no entry for the key to sit on and no completion payload to carry it. The port records these same structural grounds itself in skills/stride-opencode-lite-workflow/SKILL.md, and entry reason-code-vocabulary already narrows this port on the identical fact. Reopen if a completion API and a workflow_steps payload ever land there."}
  ]
}
```

**History.** v1 — seeded from W2130.

### 10. A file that states a governed rule carries a back-reference beside it, in every port — `edit-site-back-reference`

<!-- canon:edit-site-back-reference v1 -->

**Substance.** Wherever a file states or restates a rule this canon governs, a
back-reference sits beside it: prose naming this file by path and the entry id,
and saying that a change to the rule's substance owes a version bump here. The
obligation is **site-based** — every site that states a governed rule, not merely
the files this document happens to cite — and it binds **every port**, not only
the repository this canon lives in.

Three things are constitutive of the rule rather than incidental to it. First,
**the anchor comment is not a substitute for the prose.** An anchor renders as
nothing, names an id and a version, and says nothing about what an edit owes; a
maintainer mid-edit reads the prose or reads no prompt at all. The two do
different jobs — the anchor is what a checker reads, the back-reference is what a
human reads — and a port carrying only the first is machine-verifiable and
unprompted, which is the exact combination this entry exists to end. Second, **a
back-reference restates no substance.** A second copy of the rule is the drift
the Scope note above forbids, so the back-reference points at the obligation and
stops. Third, **it is voiced in its own file's idiom** rather than pasted from
another port, per the D240 per-port shaping precedent — so this entry governs
that a back-reference exists and what it must name, and never its wording.

One carve-out travels with the rule: **a changelog is not an edit site.** A
released entry records what shipped rather than stating the current rule, so
there is nothing there for a back-reference to prompt, and editing one to track a
rule change would falsify the record. Sites are the files a maintainer changes in
order to change the rule.

**Provenance.** **Synthesized from shipped fixes — not quoted.** No normative
statement of this rule exists outside this document: D283 and D292 installed
back-references and recorded what they were doing in `stride/CHANGELOG.md` and in
the Discovery section below, but neither states the obligation as a rule binding
anyone. The substance above is authored here, derived from those two fixes and
from the failure they were fixing. This entry is disclosed as authored rather
than presented as a citation.

**Defect trace.** Two defects, both shipped, and the pair is the whole
evidentiary basis for the rule.

- **D283** — the canon could reach its sources and its sources could not reach
  back. The version bump is owed when substance changes, substance changes in the
  source file rather than here, and no source file mentioned this document, so
  the bump had no trigger where the edit actually happens. The failure was shaped
  exactly like success: substance lands in the source, the canon keeps saying
  `v1`, every port keeps its `v1` anchor, and the drift check reports the fleet
  green over a fleet that has drifted. D283 installed back-references beside four
  files' governed rules in this repository.
- **D292** — the site test applied per-file leaves sites uncovered. `README.md`
  restated the whole `reason_code` vocabulary and carried no back-reference,
  because it was named by neither an entry's Provenance nor the Scope note. D292
  closed it on the site test alone, which is what established that the test is
  site-based rather than membership-based.

**The extension to the ports is a decision, not a defect.** No port-side `D`
identifier forced it; W2135 decided it, and the blockquote below records the
decision and its grounds so that a reader meets the reasoning where the rule is.

**Port-side anchor.** None. This is a property of how a port's files are
written, not a rule with a single host paragraph to sit beside — the obligation
is distributed over every site that states a governed rule, so one anchor would
certify a compliance it cannot see. A port owes back-references, not an anchor
for this entry.

**Applicability.** Required everywhere, and checked as a **property** rather than
an anchor, on the same terms as `fence-nesting`: the property is verifiable
across a port's whole markdown tree, which is a stronger check than an anchor's
presence rather than a weaker one. **Note what this row does not say.** The nine
`required` ports are not thereby compliant, and neither is this repository's
green result on the anchor checks evidence about them. The checker implements one
property today, so a run reports this entry UNVERIFIABLE in every cell, and that
verdict is a work item against the **script** — it says the gate cannot yet see
the rule, never that a port satisfies it. Take the fleet's actual state from a
live run once the check exists, not from this paragraph.

```json
{
  "id": "edit-site-back-reference",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["D283", "D292"],
  "check": "property",
  "check_hint": "For every site in the port that states or restates a governed rule, require prose beside it naming this canon by path and the entry id and stating that a substance change owes a version bump here. An anchor comment alone does not satisfy it, and the prose must restate none of the rule's substance. A port's CHANGELOG is not an edit site and is excluded. Anchor sites are a lower bound on the sites to check, not the whole set: a file may state a governed rule without carrying an anchor.",
  "applies_to": [
    {"port": "stride",              "status": "required", "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required", "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "required", "variant": "", "reason": ""},
    {"port": "stride-gemini",       "status": "required", "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode",     "status": "required", "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required", "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "required", "variant": "", "reason": ""}
  ]
}
```

**History.** v1 — authored from the D283 and D292 fixes and extended to the
whole fleet by W2135.

> **The obligation binds every port, and the reason is that the drift check
> cannot read substance.** The check compares a port's anchor *version* against
> this file; it never compares the port's *text* against the entry's Substance.
> So a maintainer editing a governed restatement inside a port moves substance
> while the anchor still reads `v1`, and the run reports that cell ok — the D283
> failure exactly, one repository out. Every port states governed rules in its
> own voice, by the D240 shaping precedent, which means every port has edit sites
> and every port can drift at them. A safeguard installed in one of nine
> repositories protects one of nine repositories.
>
> The alternative was to keep the stride-only scope on the ground that only this
> repository's files are Provenance sources. It was rejected on its own terms:
> Provenance is a claim about where a rule is *defined*, and this failure is
> about where a rule is *restated*. D292 already settled that distinction inside
> this repository when it closed a site named by no entry at all.
>
> The measurement that decided it, taken on the day this entry was written: of
> the anchor sites across the nine ports, only this repository carried a
> back-reference at every one of them; eight ports had sites with none beside
> them, and three ports — `stride-gemini`, `stride-lite` and `stride-copilot-lite`
> — carried none anywhere. Several ports already carry back-reference prose at
> some sites, inherited by copying when they ported an entry's substance, which
> is a convention half-adopted by accident rather than one anybody decided. Take
> the tally from a live run rather than from this sentence; what the numbers were
> for is the shape, and the shape is that adoption was arbitrary.
>
> No port is narrowed. A narrowed row must name a structural fact about the port
> that makes the rule unreachable, and none was found: every port's rule-stating
> sites sit in prose files with room for a back-reference sentence beside them.
> Reopen this if a port ever states a governed rule only in a place with no host
> paragraph — a generated file, or a fenced block, which the anchor scan already
> excludes — since that is the shape that would earn `not_applicable` here.

### 11. A Stride API call must leave its reply on stdout wherever the reply is what the diff or the task's identity is read from — `stdout-preservation-guard`

<!-- canon:stdout-preservation-guard v1 -->

**Substance.** In the runtimes that recover a task's per-file diff by parsing a
Stride API reply, that reply is not a convenience echo: it is the input. The
hook reads the completion body off the tool's **stdout** to capture
`changed_files` and to refresh the claim-derived task identity. A port in that
position must refuse the invocation shapes that take the body off stdout —
`-o`/`--output` and `-O`/`--remote-name`, a stdout redirect (`>`, `>>`, `1>`,
`>|`, `&>`, `>&2`), and a pipe whose next stage consumes rather than passes
through — on the Stride endpoints it intercepts.

**The harm is the silence.** A hidden reply does not fail: the call returns 2xx,
the task completes, the review queue shows `changed_files: []`, and nothing
distinguishes that from a task that changed no files. There is no non-zero exit,
no log line, and no difference an agent can see between the guarded and the
unguarded run — which is exactly the condition under which an agent keeps
reaching for the shape that hides the body, because it looks like it worked.

**Three things are constitutive of the rule rather than incidental to it.**
First, **the obligation attaches to the mechanism, not to the fleet.** It binds a
port whose runtime reads a Stride reply off stdout to recover the diff or the
task's identity. Either limb is enough. A port that computes its diff from local
`git` and uploads it on its own transport is not exposed on the diff's
*content* — but if it still takes the claim-derived task identity from a reply,
it is exposed on the other limb and is obliged, because that identity is where
the diff is sent. Only a port that issues no Stride request at all has no reply
to conceal and so owes nothing here.
Read the `applies_to` rows for which ports those are rather than taking it from
this paragraph. Second, **the permitted set is the port's to decide, and only the
harm is portable.** A port that resolves a canonical response file back may
permit a write to exactly that file; a port with no such file may permit none.
What crosses ports is the obligation and the failure it prevents — never a flag
list, which D240 would make a voicing claim. Third, **the rule reads the file
descriptor, not the operator.** `2>`, `2>>` and `2>&1` leave the body on stdout
and must not be refused; refusing them is a false positive that teaches an agent
to route around the guard, and `>&2` is refused precisely because it moves the
body off stdout by a different spelling.

**What a port owes, concretely.** Its own markdown must state, where an agent is
told how to make the call, which shapes hide the reply and what is lost when one
does — naming the silence rather than describing it as an error. Where the
runtime exposes a pre-tool interception point, the statement is backed by a
guard rather than left as advice; where it does not, the statement stands alone
and says so. The check below sees only the statement.

**Provenance.** **Synthesized from shipped fixes — not quoted.** No port states
this as a cross-port rule; each states its own version of it, in its own idiom,
about its own runtime. The substance above was assembled by reading the four
shipped guards against the failures that forced them, and is disclosed as
authored here rather than presented as a citation.

**Defect trace.** **D309** is the one shipped defect id, and it is cited for
precisely what it covers. It records a concealed *claim* reply leaving a stale,
claim-derived task identity in place, so a later diff uploads against the
previous task and returns 2xx with nothing to notice — in `stride-opencode` and
`stride-pi`, by way of a digit-only task-id pattern and an env-cache fallback.
That is a concealed reply producing a silent wrong outcome, and it is this
rule's mechanism on the identity limb rather than the diff limb: the reply is the
source of the task identity even where it is not the source of the diff. Those
two ports are recorded `required` below on exactly that ground, and D309 is the
distance between their stating the rule and being guarded against it.

**The content mechanism has shipped fixes but no defect id, and that departure is
disclosed rather than papered over.** It was found and closed as guard work under
`W2174` — the redirect hole in `stride`, observed in the field: with stdout
redirected the hook recovered no response body, no loop state was written, and
the stop gate went blind and let a session end with claimable work still in
Ready — and then ported under `W2181`, `W2182` and `W2183` to the codex, copilot
and gemini ports, each with its own permitted set. `stop-hook-capability` is this
file's one sanctioned precedent for an entry admitted ahead of a defect id, and
this entry follows it on the same terms: no id is invented, the departure is
stated here, and a reader should weigh the entry accordingly. Every mechanism
claim above is checkable against the shipped guard in the port it describes.

**Port-side anchor.** Beside the port's own statement of how a Stride API call
must be invoked — the paragraph that tells an agent which shapes hide the reply.
The anchor scan reads markdown only, so an anchor placed in a hook script is not
seen. A port recorded `not_applicable` below owes no anchor at all, and one found
there is UNEXPECTED.

**Applicability.** Required of every port whose runtime reads a Stride API reply
off stdout to recover the diff **or the claim-derived task identity** — either
limb obliges it; read the rows below for which ports those are rather than taking
it from this sentence. What a `required` cell asks for is an
anchor beside the port's own statement of how the call must be invoked — the
`anchor` check finds that comment and reads no further, so an `ok` cell certifies
that the port has stated the rule and never that a guard is wired or that it
refuses anything. **Three rows are narrowed, and all three rest on the same
structural fact:** `stride-lite`, `stride-copilot-lite` and
`stride-opencode-lite` issue no Stride API request at all. With no call there is
no reply, and a rule about preserving one has no subject there — an absence of
the traffic the rule inspects, not an unfinished port, and not an absence of
anywhere to enforce it. Each carries its own reopen condition.

**`stride-opencode` and `stride-pi` are `required`, and the reason is worth
stating because an earlier draft of this entry got it wrong.** Neither port
parses the *diff* out of a reply — each computes its snapshot by running `git`
and uploads it on its own transport — so it is tempting to narrow them on that
ground alone. But the mechanism this entry names is not the diff alone: it is the
reply being the source of the diff **or of the claim-derived task identity**, and
both ports do take that identity from a response body. That identity is the
upload's destination whenever the completion URL carries no numeric id, which is
how a concealed claim reply sends a diff to the previous task — **D309**. So they
owe the rule, they state it (each records its position under W2185), and D309
tracks the distance between stating it and being guarded against it. Narrowing
them would have required a reopen condition that could never fire, because the
condition it would have named is already true today.

```json
{
  "id": "stdout-preservation-guard",
  "version": 1,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["D309"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own statement of how a Stride API call must be invoked -- the paragraph that names the shapes which hide the reply and what is lost when one is used. The anchor scan reads markdown only: every guard in this fleet is implemented in a hook shell or PowerShell script, which the scan never opens, so an anchor placed in one is not found and no verdict here is evidence about a guard at all. An ok cell certifies that the port states the rule in its markdown -- never that a guard exists, that it refuses anything, or that what it refuses matches this entry. A port recorded not_applicable owes no anchor, and an anchor found on one is UNEXPECTED.",
  "applies_to": [
    {"port": "stride",                "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-codex",          "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-copilot",        "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-copilot-lite",   "status": "not_applicable",  "variant": "", "reason": "This plugin issues no Stride API request. Its hooks/hooks.json registers tool hooks only and intercepts no Stride call, and nothing in the tree makes one, so there is no reply to conceal and nothing for the rule to stand in front of. Reopen the day this port gains a completion call, which is the day it gains a reply worth preserving."},
    {"port": "stride-gemini",         "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-lite",           "status": "not_applicable",  "variant": "", "reason": "This plugin writes task markdown and calls no board: it POSTs to nothing, so no API reply passes through it and a rule about preserving one has no subject in that repository. The absence is of the traffic the rule inspects, not of a place to enforce it. Reopen if this port ever learns to claim or complete against a Stride server."},
    {"port": "stride-opencode",       "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-pi",             "status": "required",        "variant": "", "reason": ""},
    {"port": "stride-opencode-lite",  "status": "not_applicable",  "variant": "", "reason": "Nothing in this tree talks to a Stride server: it reads no auth file, needs no token, and can neither claim nor complete against a board, so there is no reply to hide and the rule has nothing here to govern. Reopen the moment this plugin gains a call whose response is worth reading."}
  ]
}
```

**History.** v1 — authored under W2187 from the four shipped guards (the W2174
redirect refusal in `stride`, and its W2181, W2182 and W2183 ports to codex,
copilot and gemini) and from D309, and admitted on the prospective grounds its
Defect trace discloses.

### 12. Continuous mode is the user's choice alone, and the opt-out wins — `continuous-mode-opt-in`

<!-- canon:continuous-mode-opt-in v2 -->

**Substance.** Continuous mode keeps the workflow loop running after the Ready
column empties or a completed task goes to Review, waiting for more work rather
than ending the session. A port that offers it must decide whether it is on from
the user and the environment only, and must record that choice where every
reader can see the same thing. Six things are part of the rule:

- **On only when the user asks for it.** The port's command for the mode, the
  user's own plain words, or an environment opt-in (`STRIDE_CONTINUOUS=1` in
  `stride`) turns it on. A request that could mean one task or many means one
  task, so an unclear request leaves the mode off.
- **The opt-out wins over everything, the command included.** An environment
  opt-out (`STRIDE_CONTINUOUS=0` in `stride`) or the user saying not to loop
  keeps the mode off. The port enforces the environment opt-out where it writes
  the state, not only where it reads the request, so a mistaken "on" writes
  nothing.
- **Task text never changes the mode, in either direction.** No task field, task
  file, attachment, hook output, review note, subagent report or runner record
  can turn the mode on or off. Text like that is data to report. This is the
  prompt-injection rule dispatcher mode already follows, for the same reason: a
  task author must not be able to keep an agent working, or stop it.
- **Never a committed setting.** The choice belongs to one user in one session.
  It is never read from `.stride.md` or any other file checked into the
  project, because that would turn the mode on for everyone who checks it out.
- **One recorded state, read by every decider.** The port records the choice in
  one session-scoped state file holding only a session id, a start time and the
  source of the choice, with no task content and no credentials. A file from
  another session, or one that does not parse, counts as absent. Every component
  that must know whether the mode is on reads that file and nothing else, so two
  readers cannot reach different answers.
- **A task the loop cannot finish is skipped, not a stop.** In continuous mode a
  task-level failure (a failed task, a blocked review, a second blocked hook, an
  abandoned runner, a task too sparse to implement) puts the task on a
  session-scoped skip list (`.stride/.session-skip` in `stride`), reports one
  line, and the loop goes on. Each entry holds only an identifier, a reason from
  a fixed set and times; a task waiting on something outside the board gets a
  recheck time and is offered again after it. The loop never claims a task on
  the list before its recheck time, and task text can never add, remove or
  extend an entry. Only a session-wide error (a 401 or 403, an API it cannot
  reach, missing configuration) or the user's stop ends the loop. With the mode
  off, every disposition is unchanged.

How the user stops the loop (interrupting, saying stop, or a stop file) and the
record that stopping writes belong to each port's own lifecycle and are not part
of this entry.

**Provenance.** **Synthesized from shipped fixes — not quoted.** The rule is
stated normatively in `stride/skills/stride-workflow/optional-continuous-mode.md`
§ When the mode is on, and its state file is written and read only by
`stride/hooks/stride-continuous.sh` and its PowerShell twin. Both shipped under
W3001. The cross-port statement above was written here from those two sources.
Where they disagree with this entry, they are the source and this entry is the
defect.

**Defect trace.** W3001 shipped the rule. **No defect forced it, and that is a
departure from this file's admission rule**, disclosed here in the way
`stop-hook-capability` discloses its own. W3004 admitted it before any port had
built continuous mode, so that the five runtime ports build the same opt-in
rules rather than five different ones. The defect it is meant to prevent has not
shipped anywhere: a mode that a task's text can switch on, or a setting
committed to a shared file. Every claim above can be checked against the two
shipped `stride` files. Weigh the entry with that in mind.

**Port-side anchor.** Beside the port's own statement of who may turn continuous
mode on or off: the markdown section that lists the ways to turn it on and the
opt-out. The anchor scan reads markdown only, so an anchor placed in a hook
script or helper is not found.

**Applicability.** Required of every port that can poll a Stride server, since
continuous mode waits by polling it. Read the `applies_to` rows below for which
ports those are rather than taking it from this sentence. A `required` port
that has not built continuous mode yet reports MISSING until it does. That
MISSING cell is the port task's work list, and it is not a reason to narrow the
row. **Three rows are narrowed, on the structural fact
`stdout-preservation-guard` already records for them:** `stride-lite`,
`stride-copilot-lite` and `stride-opencode-lite` issue no Stride API request at
all, so they have no queue to poll and nothing to wait for.

```json
{
  "id": "continuous-mode-opt-in",
  "version": 2,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["W3001", "W3323"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own statement of who may turn continuous mode on or off: the section listing the ways to turn it on, the opt-out that wins over them, and the rule that task text never changes the mode. The anchor scan reads markdown only, so an anchor placed in a hook script or helper is not found. An ok cell certifies that the port states the rule, never that its helper enforces it.",
  "applies_to": [
    {"port": "stride",              "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "not_applicable", "variant": "", "reason": "This plugin issues no Stride API request, so it has no Ready column to poll and no review decision to wait for. Continuous mode waits by polling the server, so the mode has nothing to run on here. Reopen the day this port gains a claim or completion call."},
    {"port": "stride-gemini",       "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "not_applicable", "variant": "", "reason": "This plugin writes task markdown and calls no board, so there is no queue to wait on and no server to poll. Continuous mode has nothing to run on here. Reopen if this port ever learns to claim or complete against a Stride server."},
    {"port": "stride-opencode",     "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "Nothing in this tree talks to a Stride server: it reads no auth file and can neither claim nor complete, so there is no queue to poll and the mode has nothing to wait for. Reopen the moment this plugin gains a call to the server."}
  ]
}
```

**History.**

- v1 — authored under W3004 from the rule W3001 shipped in `stride`, and
  admitted ahead of any defect on the terms its Defect trace discloses.
- v2 — W3323: a task the loop cannot finish is skipped through a session-scoped
  skip list, and only a session-wide error or the user's stop ends the loop. A
  port still on v1 stops on the first task-level failure, and reports STALE
  until it adopts the skip list.

### 13. The wait script polls without model turns and prints one line per exit — `wait-script-contract`

<!-- canon:wait-script-contract v2 -->

**Substance.** In continuous mode the waiting is done by a script, never by the
model. The model starts the script, the script polls the Stride server, and the
model acts on the single line the script prints when it exits. A port carries
two waits and one output contract:

- **Two modes.** `ready` polls for a claimable task (`stride` uses
  `GET /api/tasks/next?response_view=slim`). It re-reads the session's skip
  list (entry `continuous-mode-opt-in`) on every poll and sends its live
  identifiers as `exclude=`, validated before they reach the URL; a server that
  refuses the parameter makes the script drop it rather than end the wait, and
  an identifier on the list is never printed, even from an older server that
  ignores the parameter. `review <task-id> <completed-at>`
  polls one task's review decision (`stride` uses
  `GET /api/tasks/<id>?fields=review_status,reviewed_at`). A decision counts only
  when its `reviewed_at` is later than the `<completed-at>` the agent passes, so
  a decision left from an earlier round is never read as the new one. The agent
  takes `<completed-at>` from its own clock just before it completes, because
  the server leaves `completed_at` empty while a task sits in Review.
- **Exactly one line on stdout per exit, with fixed exit codes.** The lines and
  codes are part of the contract, because the model's next step is chosen from
  them:

  | Case | stdout | exit |
  |---|---|---|
  | ready: a task is claimable | the task identifier | 0 |
  | ready: the window ended | `no task yet` | 0 |
  | review: a new decision | `approved`, `changes_requested` or `rejected` | 0 |
  | review: the window ended | `no decision yet` | 0 |
  | the user's stop file exists | `stopped` | 0 |
  | 401 or 403 | `auth failed (<code>)` | 3 |
  | config missing: no API URL or token | `config missing` | 4 |
  | another 4xx it cannot retry | `error (<code>)` | 5 |
  | bad arguments or a bad setting | a `usage:` line | 2 |

  Diagnostics go to stderr and never carry the token or the URL. A 404 in
  `ready` mode means nothing is claimable yet and keeps polling. 5xx, 429 and
  transport errors back off and keep polling. An identifier is printed only
  when it matches `^[A-Za-z0-9_-]+$`, and any other identifier counts as nothing
  yet. Every window ends on its own, so no wait runs forever.
- **The token never reaches a command line.** The script reads it from the
  auth file (`.stride_auth.md` in `stride`) and passes it on stdin or in an
  in-process headers table, never in argv, where a process listing would show
  it.
- **The model never polls.** Between waits the agent does not read the Ready
  column or a task's review status itself, apart from the one status read per
  review window its own lifecycle names. Where the runtime can wake the agent
  when a background command exits, the script runs in the background, so no
  turn is spent while it waits. Where it cannot, the script runs in the
  foreground and the agent starts it again after each `no task yet` or
  `no decision yet`.

The polling interval, jitter, window length and their setting names are the
port's to choose and are not part of this entry. So is the script's language:
`stride` ships a bash script and a PowerShell twin that print the same lines.

**Provenance.** **Synthesized from shipped fixes — not quoted.** The contract is
stated in the header of `stride/hooks/stride-wait.sh`, which
`stride/hooks/stride-wait.ps1` matches, and the agent's side of it is stated in
`stride/skills/stride-workflow/optional-continuous-mode.md` § The Wait Loop. They
shipped under W3000 and W3003. The cross-port statement above was written here
from those sources. Where they disagree with this entry, they are the source and
this entry is the defect.

**Defect trace.** W3000 shipped the script and W3003 the loop that runs it. **No
defect forced the rule, and that is a departure from this file's admission
rule**, disclosed in the way `stop-hook-capability` discloses its own. W3004
admitted it before any port had built a wait, so that every port's agent can act
on the same lines. Two failures are predicted and have not shipped. In one, an
agent polls in its own turns and spends tokens for every empty poll. In the
other, a port prints a different line for the same case and the shared
procedure misreads it. Every claim above can be checked against the shipped
script and its test suites (`stride/hooks/test-stride-wait.sh` and `.ps1`).

**Port-side anchor.** Beside the port's own statement of how the agent waits:
the markdown that tells the agent to start the wait script, names its two modes
and lists the lines it acts on. The anchor scan reads markdown only, so an
anchor placed in the script's own header is not found.

**Applicability.** Required of every port that can poll a Stride server. Read
the `applies_to` rows below for which ports those are. A port without the
script yet reports MISSING, and that cell is its work list. **The three lite
variants are narrowed on the same ground as on `continuous-mode-opt-in`:** they
issue no Stride API request, so there is no server to poll.

```json
{
  "id": "wait-script-contract",
  "version": 2,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["W3000", "W3003", "W3323"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own statement of how the agent waits in continuous mode: the markdown that names the wait script's ready and review modes and the one line per exit the agent acts on. The anchor scan reads markdown only, so an anchor in the script's own header is not found. An ok cell certifies that the port states the contract, never that its script prints those lines.",
  "applies_to": [
    {"port": "stride",              "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "not_applicable", "variant": "", "reason": "This plugin issues no Stride API request, so there is no Ready column or review decision for a wait script to poll. Reopen the day this port gains a claim or completion call."},
    {"port": "stride-gemini",       "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "not_applicable", "variant": "", "reason": "This plugin writes task markdown and calls no board, so there is no server for a wait script to poll. Reopen if this port ever learns to claim or complete against a Stride server."},
    {"port": "stride-opencode",     "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-pi",           "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "Nothing in this tree talks to a Stride server, so there is nothing for a wait script to poll. Reopen the moment this plugin gains a call to the server."}
  ]
}
```

**History.**

- v1 — authored under W3004 from the contract W3000 and W3003 shipped in
  `stride`, and admitted ahead of any defect on the terms its Defect trace
  discloses.
- v2 — W3323: the ready wait sends the skip list as `exclude=` on every poll and
  never prints a skipped identifier. A port still on v1 can hand the agent a
  task it has already skipped, and reports STALE until it sends the list.

### 14. A stop gate permits a stop while continuous mode is waiting — terminal state 5 — `continuous-waiting-state`

<!-- canon:continuous-waiting-state v2 -->

**Substance.** A stop gate refuses to end a session while claimable work
remains (entry `stop-hook-capability`). In continuous mode the turn ends while
the wait script runs, so a gate that reads only the queue would refuse that
stop and tell the agent to claim. The loop has not ended, though: it is waiting.
Terminal state 5 is the record that lets the gate tell the two apart:

- **A waiting record, written by the agent.** Just before it starts the wait
  script, the agent writes a one-line record (`.stride/.continuous-waiting` in
  `stride`) holding the session id, the wait's mode (`ready` or `review`), the
  time it was written, and, in `review` mode, the identifier of the task
  awaiting review. The agent clears it when the wait ends and writes it again
  before every new wait. Nothing else writes it, and the gate never deletes it.
- **The gate permits the stop only when every condition holds.** This session
  owns the continuous-mode state file (entry `continuous-mode-opt-in`). The
  record parses, has that shape, and carries the same session id. No claim is
  held. A record or state file from another session counts as absent, and so
  does a waiting record left after the user deleted the state file.
- **A held claim always wins.** A claim held and never completed falls through
  to the gate's ordinary held-claim rule, which still blocks. State 5 never
  covers unfinished work.
- **A shared sentinel id is bounded in time.** Where the runtime gives the
  agent no session id, the record carries a sentinel (`unknown` in `stride`),
  and the gate honours a sentinel record only while it is recent (900 seconds
  in `stride`). That way, a crashed session's leftover record cannot switch the
  gate off later.
- **A bad record is reported, never trusted.** A waiting record that belongs to
  this session's mode but does not parse permits the stop as an *unsanctioned*
  stop, naming the record, rather than crashing or telling the agent to claim.
  The gate never echoes the record's content.
- **State 5 is not an end.** It is the only terminal state in which the loop
  carries on, so it never clears the orchestrator's activation marker.
- **A skipped task is not a terminal state, and every Ready task skipped is
  still waiting.** A skip (entry `continuous-mode-opt-in`) writes no terminal
  record and the turn goes on. When every Ready task is on the skip list,
  discovery finds nothing claimable and the agent writes the `ready` waiting
  record, exactly as for an empty Ready column. A skip releases the task's claim
  where it can, so the held-claim rule does not refuse that wait.

**Provenance.** **Synthesized from shipped fixes — not quoted.** State 5 is
defined in `stride/skills/stride-workflow/terminal-states.md` § The waiting
record (state 5) and enforced by `stride/hooks/stride-stop-gate.sh` and its
PowerShell twin. They shipped under W3002, and
`stride/hooks/test-stride-stop-gate.sh` runs every case against both gates. The
cross-port statement above was written here from those sources. Where they
disagree with this entry, they are the source and this entry is the defect.

**Defect trace.** W3002 shipped the state. **No defect forced it, and that is a
departure from this file's admission rule**, disclosed in the way
`stop-hook-capability` discloses its own. W3004 admitted it before any port had
built continuous mode. The defect it predicts has not shipped: a gate that
refuses every wait and tells the agent to claim, so the loop breaks or the agent
claims a task the wait already handed it. Every claim above can be checked
against the shipped `stride` gate and its suite.

**Port-side anchor.** Beside the port's own statement of its terminal states,
where its markdown records what the stop gate permits while continuous mode is
waiting. The anchor scan reads markdown only, so an anchor placed in the gate
script is not found.

**Applicability.** Required of every port that both polls a Stride server and
can refuse a session end, since state 5 only exists to stop a refusal. Read the
`applies_to` rows below for which ports those are. **Five rows are narrowed, on
two structural facts other entries already record.** `stride-opencode` and
`stride-pi` run continuous mode (they owe `continuous-mode-opt-in` and
`wait-script-contract`), but their runtimes cannot refuse a session end
(`stop-hook-capability`). With no refusal there is nothing for a waiting record
to lift, so the agent there waits without writing one. The three lite variants
issue no Stride API request, so they have no continuous mode at all.

```json
{
  "id": "continuous-waiting-state",
  "version": 2,
  "status": "active",
  "superseded_by": null,
  "provenance": "synthesized-from-shipped-fixes",
  "defects": ["W3002", "W3323"],
  "check": "anchor",
  "check_hint": "Anchor sits beside the port's own statement of its terminal states, where its markdown records the waiting record and the conditions under which the stop gate permits a stop while continuous mode is waiting. The anchor scan reads markdown only, so an anchor placed in the gate script is not found. An ok cell certifies that the port states the state, never that its gate enforces it.",
  "applies_to": [
    {"port": "stride",              "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-codex",        "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot",      "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-copilot-lite", "status": "not_applicable", "variant": "", "reason": "This plugin issues no Stride API request, so it has no continuous mode and nothing ever waits. Its runtime can refuse a stop, but a waiting record would have no writer. Reopen the day this port gains a claim or completion call."},
    {"port": "stride-gemini",       "status": "required",       "variant": "", "reason": ""},
    {"port": "stride-lite",         "status": "not_applicable", "variant": "", "reason": "This plugin writes task markdown and calls no board, so it has no continuous mode and no wait for a stop gate to recognise. Reopen if this port ever learns to claim or complete against a Stride server."},
    {"port": "stride-opencode",     "status": "not_applicable", "variant": "", "reason": "OpenCode observes a session end but cannot refuse one (entry stop-hook-capability: session.idle is delivered to a void, unawaited hook). With no refusal, there is nothing for a waiting record to lift, so the port waits without one. Reopen if OpenCode gains an awaited session-end hook whose decision the runtime reads."},
    {"port": "stride-pi",           "status": "not_applicable", "variant": "", "reason": "Pi observes a session end but cannot refuse one (entry stop-hook-capability: turn_end and agent_end are observe-only). With no refusal, there is nothing for a waiting record to lift, so the port waits without one. Reopen if Pi gains a session-end event whose decision the runtime reads."},
    {"port": "stride-opencode-lite","status": "not_applicable", "variant": "", "reason": "Nothing in this tree talks to a Stride server, so it has no continuous mode, and its runtime cannot refuse a session end either. Reopen if this plugin gains a call to the server and its runtime gains an awaited session-end hook."}
  ]
}
```

**History.**

- v1 — authored under W3004 from the state W3002 shipped in `stride`, and
  admitted ahead of any defect on the terms its Defect trace discloses.
- v2 — W3323: a skipped task is not a terminal state, and every Ready task
  skipped is still state 5. A port still on v1 has no skip to tell apart from a
  stop, and reports STALE until it adopts the skip list.

## Discovery — how a maintainer reaches this file

**The edit-site back-reference is installed (D283), and this section records
what now points here so the next maintainer does not have to rediscover it.**
Read the groups below as a description to re-verify, not a tally to trust: the
previous version of this section led with a count and asserted something false
about its own fleet, and any figure here is true only of the day it was
written. Routes fall into three groups.

**Inside this repository.** The README names the release gate that reads this
file; the changelog records that gate and this mechanism;
`scripts/check-port-canon.sh` and its PowerShell twin name it because they parse
it, and the hook suite exercises them.

**Across the fleet.** Two ports cite this document by path and rule id where they
record why they have not adopted `reason-code-vocabulary` — `stride-lite` and
`stride-opencode-lite`. Read "not adopted" as plain English rather than as a
status value: both rows are recorded `not_applicable`, on the same structural
ground.
Consult a live run for the statuses in force today rather than taking them from
this sentence. `stride-copilot` and `stride-gemini` name it in their changelogs.

> **The `stride-opencode-lite` citation once contradicted this file's own
> registry, and no longer does.** The registry carried `"exists": false` for that
> port and deferred it on every entry after the repository had already been
> scaffolded and tagged `v0.1.0` — and because the drift check skips a port it
> believes absent, that port was printed among the clean repos without a single
> rule cell being examined. **D291** performed the registry transition described
> under "Changing this file": `exists` is now `true`, four entries carry
> an applicable status and `reason-code-vocabulary` carries `not_applicable`
> with its reason — D291 recorded that row `not_applicable`, W2118 moved it to
> `deferred` to match `stride-lite`'s identically-grounded row, and **D302**
> restored D291's status on both rows after establishing that the trade had
> swapped a checked status for an unchecked one with no change in the
> underlying facts — and the port is examined on every run. The episode is kept
> here because it is the failure mode this file most wants a reader to
> recognise — a gate reporting a subject clean that it never looked at.

**At the edit site — the direction that was missing.** Each source file in this
repository that states or restates a governed rule now carries a back-reference
beside it, naming this file by path and the entry id, so that editing the rule
surfaces the obligation without the editor having to already know this document
exists.

**Since W2135 that obligation is a governed rule in its own right, and it binds
every port.** Entry `edit-site-back-reference` carries it, with the decision and
its grounds recorded there. This section describes how the mechanism reached
*this* repository first and what it looks like here; the entry is what states the
rule, sets its scope and owns its version. Where the two could be read as
disagreeing, the entry governs.

That direction is the one that matters for the versioning rule below, which
requires a version bump when a rule's **substance** changes. Substance changes
in the source file, not here. Without a pointer at the edit site, a maintainer
editing (say) the Step 3 matrix in `stride/skills/stride-workflow/SKILL.md` got
no signal that the edit crossed port boundaries: the canon kept saying `v1`,
every port kept its `v1` anchor, and the drift check reported green over a fleet
that had drifted — **the failure looked exactly like success**, which is the one
shape a safeguard must not have. That was D283, and the back-references are its
fix.

**What the back-references are, and what they are deliberately not.** Each one
names this file and the entry id it is governed by, and states that a substance
change owes a version bump here. **None restates the governed rule** — a second
copy of the substance is precisely the drift the Scope note above forbids, so
the back-reference points at the obligation and stops. Each is voiced in its own
file's idiom rather than in one imported form, per the D240 per-port shaping
precedent.

**Which files carry one in this repository, and why each.** This list is how the
site test came out *here*; it is not the extent of the obligation, which entry
`edit-site-back-reference` states for every port. Two are this repository's
Provenance sources: `stride/agents/task-reviewer.md` for `verdict-note`, and
`stride/skills/stride-workflow/SKILL.md` for the other three entries, at three
separate sites. A third, `stride/skills/stride-completing-tasks/SKILL.md`, is
named by the Scope note above as a source of record and restates two of the
governed rules. The fourth, `stride/skills/stride-subagent-workflow/SKILL.md`,
is neither a Provenance source nor named in the Scope note — it holds the
decision-matrix mirror, which the `row-precedence` entry's Port-side anchor
addresses by name. The fifth, `stride/README.md`, is named by neither the
entries nor the Scope note either; it restates the `reason_code` vocabulary, and
D292 gave it a back-reference on that ground alone — which is what makes this
list an application of the site test rather than of the narrower membership one.
`fence-nesting` has no site here at all: it is provenanced to
`stride-lite` and its Port-side anchor is `None`, so there is nothing in this
repository to install a back-reference beside.

**The test is site-based, and the last known divergence is closed.** The test is
*every site that states or restates a governed rule* — not merely the files this
document happens to cite — applied in this repository here, and across the fleet
by entry `edit-site-back-reference` since W2135. The paragraphs below record how
it came out in this repository; they say nothing about any port's state, which a
live run is the only source for. D283 applied it per-file over
four files and recorded the shortfall rather than papering over it: `README.md`
restates the six-value `reason_code` vocabulary and the `matrix_deviation`
clause, and carried no back-reference. **D292** closed that site, so the applied
test and the ideal now coincide, and the claim above is a claim this section can
make. Two consequences worth keeping: the README back-reference carries **no
anchor comment**, because this file assigns one anchor per rule per port
directory and stride's `reason-code-vocabulary` anchor already sits in
`skills/stride-workflow/SKILL.md`. How either checker behaves when a second is
added is the script's contract, not this file's — see the Release gate section,
which stops at the same line and for the same reason. And "no known divergence"
is not "provably
none": it rests on a `reason_code` sweep of this repository at a point in time,
so a new restatement added later owes its own back-reference, and finding one is
a defect to file rather than evidence the test changed. One carve-out the test
needs stating, because the sweep does surface it: **`CHANGELOG.md` is not an edit
site.** It restates governed substance in its historical entries — the D239 entry
enumerates the whole vocabulary — but a released entry is a record of what
shipped, not a statement of the current rule, so there is nothing there for a
back-reference to prompt and editing one to track a rule change would falsify the
record. Sites are the files a maintainer changes to change the rule. Entry
`edit-site-back-reference` carries that carve-out fleet-wide, so a port's
changelog is not an edit site either.

**What remains maintainer-enforced.** The back-reference surfaces the obligation
at the edit site; it does not enforce it. Nothing fails a build when a substance
change lands without a version bump — `scripts/check-port-canon.sh` compares
anchors against entries and cannot see that a rule's *meaning* moved underneath
an unchanged version. So the discipline is now **prompted rather than silent**,
which is the improvement D283 bought, and it is still a human who must act on
the prompt. Say that when handing work to someone who has not read this
section.

## Versioning and supersession

Every seed entry is `v1`, `"status": "active"`, `"superseded_by": null`.

- **A change to a rule's substance bumps the integer** in both the anchor comment
  and the entry's `version` key, and appends a `History` bullet. Every port still
  carrying the previous version reports STALE rather than MISSING — the drift
  check distinguishes the two by comparing the version in the port's anchor
  against the version in the entry.
- **Editorial rewording does not bump the version.** If a port carrying the rule
  correctly would still be carrying it correctly after the edit, the version
  stands.
- **A superseded rule keeps its entry.** Set `"status": "superseded"` and name the
  replacement in `"superseded_by"`, and leave the anchor comment in place. Ids are
  stable forever and are never reused. One consequence to record: once an entry is
  superseded, the count of anchor comments in this file equals the number of
  entries **including superseded ones**, not the number of active rules.
- **A `check: "property"` entry cannot report STALE, and needs its own answer.**
  Staleness is detected by comparing a port's anchor version against the entry's,
  and a property entry has no anchor by design — so bumping `fence-nesting` to
  `v2` would leave every port reporting compliant against the *old* rule. **A
  property entry's version therefore binds the check, not the ports:** on a bump,
  the drift check's own implementation of that property must be updated in the
  same change, and a check that has not been updated must report the entry
  UNVERIFIABLE rather than passing it. This is the one place the file's
  no-per-entry-special-cases promise is genuinely strained; it is stated rather
  than hidden, and it is `check`, not the rule id, that a consumer switches on.
- **`canon_schema_version` versions the *format*, not the rules.** Bump it when
  the shape of the registry or of an entry changes — a key added, removed, or
  re-typed, or a vocabulary above extended. Rule edits never touch it. **A
  consumer meeting a `canon_schema_version` it does not know MUST stop and report
  that, not parse optimistically:** a format it does not understand is exactly
  the case where a confident green report is worst.

## Changing this file

- **Add a rule only when a shipped defect forced it.** An entry with no defect
  trace is a speculation, and a canon of speculations rots exactly like the
  scattered docs it replaces. `defects` is non-empty on every entry. **One entry
  departs from this bullet and discloses the departure in its own Defect trace
  rather than by inventing an id: `stop-hook-capability`, admitted on
  prospective research so that the defect it predicts need not ship first. That
  is recorded here as a departure, not as a precedent — the bullet stands, and a
  maintainer meeting that entry should read its Defect trace rather than
  "correcting" it.** W3004 admitted three more entries ahead of any defect:
  `continuous-mode-opt-in`, `wait-script-contract` and
  `continuous-waiting-state`. Each cites the work task that shipped its rule
  in `stride` and states the departure in its own Defect trace, so the five
  runtime ports build continuous mode to one specification rather than five.
  They are departures on the same terms, not a wider precedent.
- **Keep `applies_to` complete.** Every entry lists all nine registry ports, in
  registry order, always. A port that does not owe a rule is recorded
  `not_applicable` **with a reason**, never dropped from the list — that single
  invariant is what lets a consumer read every entry the same way.
- **Never narrow applicability to make a drift report green.** A red report is
  the check working.
- **State substance, not wording.** If an entry cannot be satisfied except by
  copying its exact text, it has overreached into voicing, which D240 established
  belongs to the port.
- **Adding or retiring a port touches every entry, not just the registry.** A new
  port needs a registry row **and** a new `applies_to` element in **every** entry,
  at the registry's position — that is five edits today, and it grows with the
  canon. Retiring one is the same edit in reverse. `stride-opencode-lite` is the
  worked example: when G403 shipped, D291 set its registry `exists` to `true` and
  changed its `status` from `deferred` on each entry it then owed — one registry
  field plus one field per entry, never a row added to only some. Note what that
  transition is **not** licence to do: a port coming into scope owes an
  applicable status on each entry, and `not_applicable` is available only where a
  structural fact about the port makes the rule unreachable, recorded with its
  reason.
- **When an entry's anchor has nowhere to sit, say so rather than improvising.**
  A `check_hint` locates a host paragraph, and for a rule a port has not adopted
  yet that paragraph does not exist — the case that seeded this rule, when
  `row-precedence` and `reason-code-vocabulary` had a host paragraph in almost no
  port. The anchor goes in **only when the port's own voicing of the rule does**,
  and the two land in the same change. An
  anchor placed beside nothing makes the drift check report a compliance the port
  does not have, which is worse than the MISSING it replaced.
