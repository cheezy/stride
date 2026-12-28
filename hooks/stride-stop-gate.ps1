# stride-stop-gate.ps1 — Stop gate: refuses to end a session while a claimable
# Stride task remains.
#
# PowerShell companion to stride-stop-gate.sh for native Windows. The bash half
# execs this script when it detects Windows; hooks.json only ever registers the
# .sh.
#
# INPUT CONTRACT — $env:CLAUDE_PROJECT_DIR/.stride/.loop-state.json, written on
# a successful completion by stride-hook's W2123 path and cleared on ANY claim.
# Exactly four keys:
#   {"identifier":"W123","needs_review":false,"completed_at":"<ISO8601-Z>","session_id":"<id>"}
# Its presence means a completion happened and no claim has followed it yet;
# its absence means there is nothing to gate on.
#
# BLOCK CONDITIONS (two, mutually exclusive; the shell half's header states
# both in full): an UNFOLLOWED COMPLETION — the loop-state file exists AND its
# needs_review is the JSON boolean false AND GET /api/tasks/next answers 200
# with a non-empty .data.identifier — and a HELD CLAIM (W2178).
#
# PERMIT — everything else: no file, malformed file, needs_review not false,
# no API URL or token, transport failure, timeout, any non-200 (an empty Ready
# queue answers 404, so "no task" and "non-200" are the same wire event), a
# 200 with no usable identifier, or a spent re-block budget. And (W2255,
# W3324) while the Stop input lists a running stride subagent — a
# stride:task-runner included — inside its wait window, on either condition;
# and (W3324) when the next task is on this session's skip list, which also
# goes out as exclude= (a 422 for it is asked once more without it).
#
# EXIT 2 IS THE LOAD-BEARING MECHANISM; the stdout object is best-effort
# enrichment carrying both documented Stop output spellings — the current
# hookSpecificOutput form and the legacy decision/reason pair — in ONE
# document, since two concatenated documents fail a strict parse (D238).
#
# Registered for Stop ONLY, never SubagentStop.
#
# Never echoes the token: it is read by Resolve-StrideApiToken, reaches exactly
# one place — the Authorization header — and is never logged or interpolated.
#
# DOCUMENTED DIVERGENCE from the bash half: Windows PowerShell 5.1 has no
# connect-timeout, so -TimeoutSec bounds the whole request and this half has
# ONE bound where bash has two (--connect-timeout 3 plus --max-time 5). The
# hooks.json timeout remains an independent backstop on both.
#
# Exit codes:
#   0 — stop permitted
#   2 — stop blocked

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ProjectDir = if ($env:CLAUDE_PROJECT_DIR) { $env:CLAUDE_PROJECT_DIR } else { '.' }
# (D600) A project folder can hold files someone else made, so no write to the
# plugin's state may follow a link out of it.

# The attributes of what is at $Path itself, a link (a dangling one too) never
# followed; -1 when nothing is there.
function Get-StridePathAttribute {
    param([string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    return [int](New-Object System.IO.FileInfo($full)).Attributes
}

function Test-StrideLink {
    param([string]$Path)
    $a = Get-StridePathAttribute -Path $Path
    return ($a -ne -1 -and ($a -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# Removes a link and leaves what it points at alone. Anything else stays.
function Remove-StrideLink {
    param([string]$Path)
    if (-not (Test-StrideLink -Path $Path)) { return }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    try { [System.IO.File]::Delete($full) } catch { }
    # Windows removes a link to a directory only as a directory.
    if (Test-StrideLink -Path $Path) { try { [System.IO.Directory]::Delete($full, $false) } catch { } }
}

# Renames the finished temporary file $Tmp onto the state file $Dest. A link
# there is removed first: Move-Item would move INTO a linked directory. Throws
# when it cannot, so the caller's catch cleans up.
function Move-StrideStateFile {
    param([string]$Tmp, [string]$Dest)
    Remove-StrideLink -Path $Dest
    if ((Test-StrideLink -Path $Dest) -or (Test-Path -LiteralPath $Dest -PathType Container)) {
        throw 'the state path is not a file'
    }
    Move-Item -LiteralPath $Tmp -Destination $Dest -Force -ErrorAction Stop
}

# (D600) A .stride that is a link is never used: below a file, no path exists.
$StrideDir = Join-Path $ProjectDir '.stride'
if (Test-StrideLink -Path $StrideDir) {
    if ($env:OS -eq 'Windows_NT') { $StrideDir = Join-Path $PSCommandPath '.stride' } else { $StrideDir = '/dev/null/.stride' }
}
$LoopStateFile = Join-Path $StrideDir '.loop-state.json'
$BlockCounterFile = Join-Path $StrideDir '.stop-gate-blocks'
# Through a temporary file and a rename, so a link there is never written
# through. Throws when it cannot.
function Write-BlockCount {
    param([string]$Line)
    $tmp = Join-Path $StrideDir ('state.' + [guid]::NewGuid().ToString('N'))
    try {
        Set-Content -LiteralPath $tmp -Value $Line -Encoding UTF8 -ErrorAction Stop
        Move-StrideStateFile -Tmp $tmp -Dest $BlockCounterFile
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
}
# (W2125) The record carrying the two terminal states that cannot be derived —
# an explicit user halt, and an unrecoverable error. The full contract is in
# skills/stride-workflow/terminal-states.md.
$TerminalStateFile = Join-Path $StrideDir '.terminal-state.json'
# (W2178) Written only by stride-hook; read here as a POINTER, never as a fact:
# its TASK_IDENTIFIER survives a completion, an unclaim, and the session that
# wrote it. The live task is the fact.
$EnvCacheFile = Join-Path $ProjectDir '.stride-env-cache'
# (W3324) The session's skip list, read only through stride-skip-list.ps1,
# which validates every identifier. A task on it is never named claimable here.
$SkipFilePath = Join-Path $StrideDir '.session-skip'
# BLOCK CONDITIONS (two, mutually exclusive — see the shell half's header for
# the full statement). The loop-state file's presence selects which applies, so
# at most ONE API call is made on any path but one (a 422 for exclude=, asked
# once more without it, W3324): an unfollowed completion, or a held claim that
# was never completed.

# How many times this gate refuses ONE unfollowed completion before letting the
# session go. The intended path needs exactly one block — the claim that
# follows clears the loop state — so 2 leaves a single block of margin.
# Wedging a session is strictly worse than missing a gate.
$MaxBlocks = 2
if ($env:STRIDE_STOP_GATE_MAX_BLOCKS) {
    # Nine digits maximum, matching the bash twin. TryParse already rejects an
    # oversized value here, but the halves must agree on WHICH values are
    # honoured, not merely on failing safe.
    $parsedMax = 0
    if ($env:STRIDE_STOP_GATE_MAX_BLOCKS -cmatch '\A[0-9]{1,9}\z' -and
        [int]::TryParse($env:STRIDE_STOP_GATE_MAX_BLOCKS, [ref]$parsedMax) -and $parsedMax -ge 0) {
        $MaxBlocks = $parsedMax
    }
}

# The gate speaks only when it had something to gate on: the quiet paths — no
# jq, a re-firing stop, and above all the no-loop-state case that fires on every
# Stop event in any project — stay silent, so the one channel carrying the state
# does not become noise a reader learns to skip.
function Exit-PermitState {
    param([string]$State)
    [Console]::Error.WriteLine("stride-stop-gate: permitting the stop under sanctioned terminal state $State")
    exit 0
}

# A stop fitting none of the five is not filed under a further state — it is
# reported as what it is. The gate still permits; the stop becomes visible.
function Exit-PermitUndetermined {
    param([string]$Why)
    [Console]::Error.WriteLine("stride-stop-gate: permitting the stop, but no sanctioned terminal state could be determined ($Why) — this stop is unsanctioned")
    exit 0
}

# --- Escape hatch ---
if ($env:STRIDE_ALLOW_STOP -eq '1') {
    # Named rather than silent: it fires only when a human deliberately set the
    # variable, so there is no noise cost, and "the override was used and no
    # sanctioned state was established" is what the record should show.
    Exit-PermitUndetermined -Why 'STRIDE_ALLOW_STOP=1 was set'
}

function Reset-BlockCounter {
    if (Test-Path -LiteralPath $BlockCounterFile) {
        Remove-Item -LiteralPath $BlockCounterFile -Force -ErrorAction SilentlyContinue
    }
}

# Blocks recorded so far for THIS completion. Keyed on the loop-state
# identifier — the task just completed — and NOT on the claimable task's
# identifier, which can change between attempts when another agent takes the
# head of the queue; keying on that would silently reset the count and restore
# the unbounded loop this guard prevents.
function Get-BlockCount {
    param([string]$Key)
    if (-not (Test-Path -LiteralPath $BlockCounterFile)) { return 0 }
    try {
        $line = (Get-Content -LiteralPath $BlockCounterFile -Raw -ErrorAction Stop).Trim()
    } catch {
        return 0
    }
    if (-not $line) { return 0 }
    $parts = $line -split '\s+'
    if ($parts.Count -lt 2) { return 0 }
    if ($parts[0] -cne $Key) { return 0 }
    $n = 0
    if (-not [int]::TryParse($parts[1], [ref]$n)) { return 0 }
    if ($n -lt 0) { return 0 }
    return $n
}

# (D599) The same rules as stride-hook.ps1's Read-HeartbeatAuth: https, or plain
# http to this computer only, and characters that cannot start a new header line.
function Resolve-StrideApiUrl {
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    $url = ''
    if (Test-Path -LiteralPath $auth) {
        $line = Get-Content -LiteralPath $auth | Where-Object { $_ -match '\*\*API URL:\*\*' } | Select-Object -First 1
        if ($line -and $line -match '`https?://[^`]*|https?://[^`<>)"\s]+') { $url = $Matches[0].TrimStart('`') }
    }
    if ($url.EndsWith('/')) { $url = $url.Substring(0, $url.Length - 1) }
    if ($url -cnotmatch '\A(https://[A-Za-z0-9._:-]+|http://(localhost|127\.0\.0\.1)(:[0-9]+)?)(/[A-Za-z0-9._/-]*)?\z') { return '' }
    if ($url -like 'http://*' -and $PSVersionTable.PSVersion.Major -ge 6) {
        # (D599) PowerShell 7 sends even a request to this computer through a
        # proxy named in http_proxy; Windows PowerShell never does.
        [System.Net.Http.HttpClient]::DefaultProxy = New-Object System.Net.WebProxy
    }
    return $url
}

# The production `**API Token:**` line, deliberately NOT `**Local API Token:**`.
# Never logged.
function Resolve-StrideApiToken {
    $auth = Join-Path $ProjectDir '.stride_auth.md'
    $token = ''
    if (Test-Path -LiteralPath $auth) {
        $line = Get-Content -LiteralPath $auth | Where-Object { $_ -match '\*\*API Token:\*\*' } | Select-Object -First 1
        if ($line -and $line -match '`([^`]+)`') { $token = $Matches[1] }
    }
    if ($token -cnotmatch '\A[A-Za-z0-9._~+/=-]+\z') { return '' }
    return $token
}

# Same charset rule the writer enforces (loop_state_safe / Test-LoopStateSafe).
function Test-IdentifierShaped {
    param([string]$Value)
    if (-not $Value) { return $false }
    if ($Value.Length -gt 64) { return $false }
    return ($Value -cmatch '\A[A-Za-z0-9_.:-]+\z')
}

# ONE JSON document on stdout — two concatenated documents fail a strict parse,
# which this repo has already been bitten by (D238) — carrying both candidate
# Stop output spellings as sibling keys.
function Invoke-Block {
    param([string]$Reason)
    # Carries BOTH documented spellings as sibling keys of ONE object: the
    # current hookSpecificOutput form, and the legacy decision/reason pair that
    # Anthropic's own reference stop hook still emits. A harness honouring only
    # the legacy names would otherwise get the block (from exit 2) without the
    # reason text, which is the one thing this object exists to deliver.
    $obj = [ordered]@{
        decision           = 'block'
        reason             = $Reason
        systemMessage      = $Reason
        hookSpecificOutput = [ordered]@{
            hookEventName            = 'Stop'
            permissionDecision       = 'deny'
            permissionDecisionReason = $Reason
        }
    }
    Write-Output ($obj | ConvertTo-Json -Compress -Depth 5)
    [Console]::Error.WriteLine("stride-stop-gate: $Reason")
    exit 2
}

# --- A running stride subagent defers the gate (W2255, W3324) ---
# Exits 0 with a permit when the Stop input lists a running stride subagent
# whose wait is inside its window; otherwise returns and the caller applies
# the gate. -Clause completes the permit sentence: "still holds a claim" or
# "completed with no claim after it".
function Exit-IfSubagentRunning {
    param([string]$Ident, [string]$Clause)
    # (W2255, W3324) A stride subagent is still running for $Ident: the claim
    # it holds, or the task it just completed. The twin of the bash
    # permit_if_subagent_running; read its comment for the measured
    # background_tasks shape, the exact-type allow-list and the time bound.
    # Strict on purpose: an array only, string fields, case-SENSITIVE exact
    # matches, so both halves agree on every malformed shape.
    $pendingTypes = @('stride:task-explorer', 'stride:task-reviewer', 'stride:task-decomposer',
        'stride:task-enricher', 'stride:task-runner', 'stride:hook-diagnostician',
        'stride-security-review:security-reviewer', 'stride-exploratory-testing:explorer',
        'stride-exploratory-testing:charter-generator', 'Plan')
    $pending = @()
    $pendingIds = @()
    if ($rawInput -and $rawInput.TrimStart().StartsWith('{')) {
        try {
            $pendIn = $rawInput | ConvertFrom-Json
            if ($pendIn -is [PSCustomObject] -and $pendIn.PSObject.Properties.Match('background_tasks').Count -gt 0 -and
                $pendIn.background_tasks -is [System.Array]) {
                foreach ($bt in $pendIn.background_tasks) {
                    if ($bt -isnot [PSCustomObject]) { continue }
                    $props = $bt.PSObject.Properties.Name
                    if (-not (($props -contains 'type') -and ($props -contains 'status') -and ($props -contains 'agent_type') -and ($props -contains 'id'))) { continue }
                    if (($bt.type -isnot [string]) -or ($bt.status -isnot [string]) -or ($bt.agent_type -isnot [string]) -or ($bt.id -isnot [string])) { continue }
                    # Ordinal, not -cne/-cnotcontains: those compare by culture and ignore
                    # NUL, U+00AD and U+200B, which bash's exact jq match rejects (W3324).
                    if (-not [string]::Equals($bt.type, 'subagent', [StringComparison]::Ordinal) -or
                        -not [string]::Equals($bt.status, 'running', [StringComparison]::Ordinal)) { continue }
                    $typeKnown = $false
                    foreach ($pt in $pendingTypes) { if ([string]::Equals($pt, $bt.agent_type, [StringComparison]::Ordinal)) { $typeKnown = $true } }
                    if (-not $typeKnown) { continue }
                    if ($bt.id -cnotmatch '\A[A-Za-z0-9_-]{1,64}\z') { continue }
                    $pending += ('{0} ({1})' -f $bt.agent_type, $bt.id)
                    $pendingIds += $bt.id
                }
            }
        } catch {
            $pending = @()
            $pendingIds = @()
        }
    }
    $stopPendingFile = Join-Path $StrideDir '.stop-pending-since.json'
    $stopPendingMaxSecs = 1800
    if ($pending.Count -gt 0) {
        $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $idsSorted = [string[]]@($pendingIds)
        [Array]::Sort($idsSorted, [StringComparer]::Ordinal)
        $agentsKey = ($idsSorted -join ',')
        $since = $null
        try {
            if (Test-Path -LiteralPath $stopPendingFile -PathType Leaf) {
                $spRaw = Get-Content -Raw -LiteralPath $stopPendingFile
                if ($spRaw -and $spRaw.TrimStart().StartsWith('{')) {
                    $sp = $spRaw | ConvertFrom-Json
                    $spNames = $sp.PSObject.Properties.Name
                    if ($sp -is [PSCustomObject] -and ($spNames -contains 'identifier') -and ($spNames -contains 'agents') -and
                        ($spNames -contains 'since_epoch') -and ($sp.identifier -is [string]) -and ($sp.agents -is [string]) -and
                        ($sp.identifier -ceq $Ident) -and ($sp.agents -ceq $agentsKey)) {
                        $e = $sp.since_epoch
                        # A since_epoch later than now is no record: a fresh wait, not a hung one (W3324).
                        if ((($e -is [int]) -or ($e -is [long]) -or (($e -is [double]) -and ([math]::Floor($e) -eq $e))) -and $e -ge 0 -and $e -le $nowEpoch) {
                            $since = [long]$e
                        }
                    }
                }
            }
        } catch { $since = $null }
        $recorded = $true
        if ($null -eq $since) {
            $since = $nowEpoch
            $recorded = $false
            if (-not ((Test-Path -LiteralPath $stopPendingFile) -and -not (Test-Path -LiteralPath $stopPendingFile -PathType Leaf))) {
                $spTmp = $null
                try {
                    $spDir = $StrideDir
                    if (-not (Test-Path -LiteralPath $spDir)) { New-Item -ItemType Directory -Force -Path $spDir -ErrorAction Stop | Out-Null }
                    $spTmp = Join-Path $spDir ("stop-pending.{0}.tmp" -f ([System.IO.Path]::GetRandomFileName()))
                    [System.IO.File]::WriteAllText($spTmp, (([ordered]@{ identifier = $Ident; agents = $agentsKey; since_epoch = $nowEpoch } | ConvertTo-Json -Compress) + "`n"))
                    Move-StrideStateFile -Tmp $spTmp -Dest $stopPendingFile
                    $recorded = $true
                } catch {
                    if ($spTmp -and (Test-Path -LiteralPath $spTmp)) { Remove-Item -LiteralPath $spTmp -Force -ErrorAction SilentlyContinue }
                }
            }
        }
        $waited = $nowEpoch - $since
        if (-not $recorded) {
            [Console]::Error.WriteLine(("stride-stop-gate: a stride subagent is running for {0}, but its wait could not be recorded, so it cannot be time-bounded; applying the gate" -f $Ident))
        } elseif ($waited -ge 0 -and $waited -le $stopPendingMaxSecs) {
            [Console]::Error.WriteLine(("stride-stop-gate: permitting the stop: {0} {1} and a stride subagent is still running: {2}. Its completion re-invokes the session, and this gate applies again then." -f $Ident, $Clause, ($pending -join ', ')))
            exit 0
        } else {
            [Console]::Error.WriteLine(("stride-stop-gate: a stride subagent has been pending for {0} for over {1} seconds; treating it as hung and applying the gate" -f $Ident, $stopPendingMaxSecs))
        }
    } else {
        Remove-Item -LiteralPath $stopPendingFile -Force -ErrorAction SilentlyContinue
    }
}

# --- Read the Stop payload ---
$rawInput = @($input) -join "`n"

# Defensive read of stop_hook_active: where it exists it marks a Stop
# re-firing after this hook's own block. It is NOT in the current published
# schema, so it is a bonus and never depended on — the counter is the guarantee.
if ($rawInput) {
    try {
        $stopObj = $rawInput | ConvertFrom-Json
        if ($null -ne $stopObj -and
            $stopObj.PSObject.Properties.Match('stop_hook_active').Count -gt 0 -and
            $stopObj.stop_hook_active -eq $true) {
            exit 0
        }
    } catch {
        # An unparseable Stop payload is not a reason to block.
    }
}

# --- Terminal states 3 and 4, from the recorded file (W2125) ---
# Deliberately BEFORE the loop-state test: a halt and an unrecoverable error are
# terminal whether or not a completion is awaiting a claim. Every rejection
# falls through to the normal logic rather than exiting, so a malformed or
# foreign record can never disable the gate — only fail to permit.
if (Test-Path -LiteralPath $TerminalStateFile) {
    $tsRec = $null
    try {
        $tsRaw = (Get-Content -LiteralPath $TerminalStateFile -Raw -ErrorAction Stop)
        # The raw text must be a JSON OBJECT. ConvertFrom-Json returns a
        # one-element array as the element itself, so `[ {...} ]` silently
        # became the record on this half while the bash twin refused it — the
        # same file ending a session on one host and not the other.
        if ($tsRaw -and $tsRaw.TrimStart() -clike '{*') {
            $tsRec = $tsRaw | ConvertFrom-Json
        }
    } catch {
        $tsRec = $null
    }
    if ($null -ne $tsRec -and $tsRec -is [PSCustomObject]) {
        $tsKind = ''
        if ($tsRec.PSObject.Properties.Match('kind').Count -gt 0 -and $tsRec.kind -is [string]) {
            $tsKind = [string]$tsRec.kind
        }
        $tsSid = ''
        if ($tsRec.PSObject.Properties.Match('session_id').Count -gt 0) {
            $tsSid = [string]$tsRec.session_id
        }

        # Session identity first, because it is exact: a record from an earlier
        # session is recognisably foreign and is ignored. That is what stops a
        # stale record silently switching the gate off, which is strictly worse
        # than a refused stop.
        $tsCurrent = ''
        if ($rawInput) {
            try {
                $tsIn = $rawInput | ConvertFrom-Json
                if ($null -ne $tsIn -and $tsIn.PSObject.Properties.Match('session_id').Count -gt 0) {
                    $tsCurrent = [string]$tsIn.session_id
                }
            } catch {
                $tsCurrent = ''
            }
        }
        if (-not $tsCurrent) { $tsCurrent = [string]$env:CLAUDE_SESSION_ID }

        # 'unknown' is a SENTINEL, not an identity. Letting the exact-match
        # branch fire when both sides carried it skipped the window entirely and
        # honoured a six-year-old record — the gate silently off, which this
        # design ranks as the worst outcome available.
        $tsOk = $false
        # recorded_at_epoch must be a NUMBER here, not merely present: the bash
        # twin populates its epoch only for a JSON number, so a string, null or
        # object epoch was honoured on this half and ignored on the other — the
        # same divergence family as the four already closed, and the fallback
        # branch below already got this right.
        $tsEpochTyped = $false
        if ($tsRec.PSObject.Properties.Match('recorded_at_epoch').Count -gt 0 -and
            $tsRec.recorded_at_epoch -isnot [string]) {
            $tsEpochProbe = [int64]0
            if ([int64]::TryParse([string]$tsRec.recorded_at_epoch, [ref]$tsEpochProbe)) {
                $tsEpochTyped = $true
            }
        }
        if ($tsSid -and ($tsSid -cne 'unknown') -and
            $tsCurrent -and ($tsCurrent -cne 'unknown') -and
            ($tsSid -ceq $tsCurrent) -and $tsEpochTyped) {
            $tsOk = $true
        } elseif (($tsSid -ceq 'unknown') -and ((-not $tsCurrent) -or ($tsCurrent -ceq 'unknown'))) {
            # Neither side knows its session, so identity cannot decide it.
            # Fall back to a short window — heuristic only where it must be.
            # The writer stores the literal 'unknown' rather than a uuid for
            # exactly this reason: a uuid is foreign to every session, so state
            # 3 would be permanently unreachable with nothing to show why.
            if ($tsRec.PSObject.Properties.Match('recorded_at_epoch').Count -gt 0) {
                $tsEpoch = 0
                if ($tsRec.recorded_at_epoch -isnot [string] -and
                    [int64]::TryParse([string]$tsRec.recorded_at_epoch, [ref]$tsEpoch)) {
                    $tsAge = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $tsEpoch
                    if ($tsAge -ge 0 -and $tsAge -le 900) { $tsOk = $true }
                }
            }
        }

        if ($tsOk) {
            if ($tsKind -ceq 'halt') {
                # The record states THAT a halt occurred and WHEN — it carries
                # no quote of the user's message, by contract. A user's words
                # can contain a pasted credential, customer data, or a private
                # path, and this file persists past the turn, so the transcript
                # keeps the words and the record keeps only the fact and the
                # timestamp that locate them. kind, session and epoch are
                # already validated above.
                Exit-PermitState -State '3 (the user halted the loop)'
            } elseif ($tsKind -ceq 'error') {
                # Machine-produced evidence, not an assertion. A recoverable
                # hook failure is not this state; honouring one would permit any
                # stop after any failed hook — a fifth state in state 4's
                # clothes.
                # exit_code is checked WIDTH-INDEPENDENTLY: ConvertFrom-Json
                # yields Int64 for a JSON number, so `-is [int]` (Int32)
                # rejects a perfectly valid record and state 4 becomes
                # unreachable on this half alone — a divergence in exactly the
                # check the two halves must agree on. Strings are still
                # refused, matching the bash twin's `type == "number"`.
                $tsExit = $null
                if ($tsRec.PSObject.Properties.Match('exit_code').Count -gt 0 -and
                    $tsRec.exit_code -isnot [string]) {
                    $tsExitParsed = [int64]0
                    if ([int64]::TryParse([string]$tsRec.exit_code, [ref]$tsExitParsed)) {
                        $tsExit = $tsExitParsed
                    }
                }
                # Bounded, machine-produced evidence only: a non-zero exit
                # code and a step name from the workflow's own vocabulary. NO
                # command string and NO stderr capture — a Stride command
                # routinely carries a bearer token and stderr carries whatever
                # the failing tool printed, and neither belongs in a file that
                # outlives the turn.
                $tsStep = ''
                if ($tsRec.PSObject.Properties.Match('step').Count -gt 0 -and
                    $tsRec.step -is [string]) {
                    $tsStep = [string]$tsRec.step
                }
                if ($null -ne $tsExit -and $tsExit -ne 0 -and
                    $tsExit -gt -2147483648 -and $tsExit -lt 2147483648 -and
                    ($tsStep -cmatch '\A[a-z_]{1,32}\z')) {
                    Exit-PermitState -State '4 (an unrecoverable error was recorded)'
                }
            }
        }
    }
}

# --- Terminal state 5: continuous mode is waiting for work (W3002) ---
# The shell half's comment states the full rule. In short: the waiting record
# permits a stop only when the mode file belongs to this session, the record's
# session_id equals the mode file's (and, for the 'unknown' sentinel, the record
# is at most 900 seconds old), and no claim is held. Every rejection falls
# through; the gate never deletes either file and never echoes their content. A
# record that is ours but malformed is reported as unsanctioned, unless a claim
# is held, when the held-claim rule decides.
$ContinuousModeFile = Join-Path $StrideDir '.continuous-mode'
$ContinuousWaitingFile = Join-Path $StrideDir '.continuous-waiting'
if ((Test-Path -LiteralPath $ContinuousWaitingFile) -and (Test-Path -LiteralPath $ContinuousModeFile)) {
    $cwCurrent = ''
    if ($rawInput) {
        try {
            $cwIn = $rawInput | ConvertFrom-Json
            if ($null -ne $cwIn -and $cwIn -is [PSCustomObject] -and
                $cwIn.PSObject.Properties.Match('session_id').Count -gt 0 -and
                $cwIn.session_id -is [string]) {
                $cwCurrent = [string]$cwIn.session_id
            }
        } catch {
            $cwCurrent = ''
        }
    }
    if (-not $cwCurrent) { $cwCurrent = [string]$env:CLAUDE_SESSION_ID }

    $cwModeSid = ''
    try {
        $cwModeRaw = (Get-Content -LiteralPath $ContinuousModeFile -Raw -ErrorAction Stop)
        if ($cwModeRaw -and $cwModeRaw.TrimStart() -clike '{*') {
            $cwMode = $cwModeRaw | ConvertFrom-Json
            if ($null -ne $cwMode -and $cwMode -is [PSCustomObject] -and
                $cwMode.PSObject.Properties.Match('session_id').Count -gt 0 -and
                $cwMode.session_id -is [string] -and
                ([string]$cwMode.session_id -cmatch '\A[A-Za-z0-9_-]+\z')) {
                $cwModeSid = [string]$cwMode.session_id
            }
        }
    } catch {
        $cwModeSid = ''
    }
    $cwModeOurs = $false
    if ($cwModeSid -ceq 'unknown') {
        $cwModeOurs = $true
    } elseif ($cwModeSid -and ($cwModeSid -ceq $cwCurrent)) {
        $cwModeOurs = $true
    }

    if ($cwModeOurs) {
        $cwHeld = $false
        if (-not (Test-Path -LiteralPath $LoopStateFile) -and (Test-Path -LiteralPath $EnvCacheFile)) {
            foreach ($cwLine in (Get-Content -LiteralPath $EnvCacheFile -ErrorAction SilentlyContinue)) {
                if ($cwLine -cmatch "\ATASK_STATUS='in_progress'\z") { $cwHeld = $true }
            }
        }

        # Validate the whole shape; identifier is required for 'review' and
        # optional (absent or null) for 'ready'. It is validated, never printed.
        $cwSid = ''
        $cwEpoch = $null
        try {
            $cwRaw = (Get-Content -LiteralPath $ContinuousWaitingFile -Raw -ErrorAction Stop)
            $cwRec = $null
            if ($cwRaw -and $cwRaw.TrimStart() -clike '{*') { $cwRec = $cwRaw | ConvertFrom-Json }
            if ($null -ne $cwRec -and $cwRec -is [PSCustomObject]) {
                $cwProps = $cwRec.PSObject.Properties
                $cwModeVal = ''
                if ($cwProps.Match('mode').Count -gt 0 -and $cwRec.mode -is [string]) { $cwModeVal = [string]$cwRec.mode }
                $cwIdentOk = $false
                $cwHasIdent = ($cwProps.Match('identifier').Count -gt 0 -and $null -ne $cwRec.identifier)
                if ($cwHasIdent) {
                    $cwIdentOk = ($cwRec.identifier -is [string] -and
                                  ([string]$cwRec.identifier -cmatch '\A[A-Za-z0-9_-]{1,64}\z'))
                } else {
                    $cwIdentOk = ($cwModeVal -ceq 'ready')
                }
                # recorded_at_epoch: a whole JSON number, not a string, in range.
                $cwEpochOk = $false
                if ($cwProps.Match('recorded_at_epoch').Count -gt 0 -and
                    $null -ne $cwRec.recorded_at_epoch -and
                    $cwRec.recorded_at_epoch -isnot [string] -and
                    $cwRec.recorded_at_epoch -isnot [bool]) {
                    # Any JSON number type (ConvertFrom-Json yields Int32, Int64,
                    # Double or Decimal depending on host and spelling), held to
                    # the bash twin's rule: a whole number in [0, 1e11).
                    $cwEpochNum = $cwRec.recorded_at_epoch
                    if (($cwEpochNum -is [int] -or $cwEpochNum -is [int64] -or
                         $cwEpochNum -is [double] -or $cwEpochNum -is [decimal]) -and
                        [double]$cwEpochNum -ge 0 -and [double]$cwEpochNum -lt 100000000000 -and
                        [double]$cwEpochNum -eq [math]::Floor([double]$cwEpochNum)) {
                        $cwEpochOk = $true
                        $cwEpoch = [int64][double]$cwEpochNum
                    }
                }
                if ($cwProps.Match('session_id').Count -gt 0 -and $cwRec.session_id -is [string] -and
                    ([string]$cwRec.session_id -cmatch '\A[A-Za-z0-9_-]+\z') -and
                    (($cwModeVal -ceq 'ready') -or ($cwModeVal -ceq 'review')) -and
                    $cwIdentOk -and $cwEpochOk) {
                    $cwSid = [string]$cwRec.session_id
                }
            }
        } catch {
            $cwSid = ''
        }

        if (-not $cwSid) {
            if (-not $cwHeld) {
                Exit-PermitUndetermined -Why 'the continuous-waiting record could not be parsed'
            }
        } else {
            $cwOk = $false
            if ($cwSid -ceq $cwModeSid) {
                if ($cwModeSid -ceq 'unknown') {
                    $cwAge = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $cwEpoch
                    if ($cwAge -ge 0 -and $cwAge -le 900) { $cwOk = $true }
                } else {
                    $cwOk = $true
                }
            }
            if ($cwOk -and -not $cwHeld) {
                Exit-PermitState -State '5 (continuous mode is waiting for work)'
            }
        }
    }
}

# --- No loop state: nothing to gate on, OR a claim is still held (W2178) ---
#
# The loop-state file is written by a completion and cleared by ANY claim, so
# its presence names the LAST lifecycle event. Present -> a completion, and the
# W2124 condition below applies unchanged. Absent -> a claim with no completion
# after it, which is the second block condition. The two are the sides of one
# file test, so they are mutually exclusive and the gate still makes AT MOST
# ONE bounded API call on every path.
if (-not (Test-Path -LiteralPath $LoopStateFile)) {
    # LOCAL PRE-FILTER, and a filter rather than the evidence. Both keys are
    # refreshed only at claim time or from a hook's own server-supplied env, and
    # a claim whose response did not parse KEEPS the previous task's values -- so
    # a passing pre-filter proves nothing, and a failing one costs only a missed
    # gate, which is the safe side. What it buys is the thing an exit-path hook
    # cannot afford to lose: on the overwhelming majority of stops it is one
    # file read and no network.
    $heldIdent = ''
    $heldInProgress = $false
    if (Test-Path -LiteralPath $EnvCacheFile) {
        foreach ($line in (Get-Content -LiteralPath $EnvCacheFile -ErrorAction SilentlyContinue)) {
            # The writer single-quote escapes values. Anchored and case-sensitive,
            # matching the shell half's grep exactly so the two cannot disagree.
            if (-not $heldIdent -and $line -cmatch "\ATASK_IDENTIFIER='([A-Za-z0-9_.:-]{1,64})'\z") {
                $heldIdent = $Matches[1]
            }
            if ($line -ceq "TASK_STATUS='in_progress'") { $heldInProgress = $true }
        }
    }
    # A dot segment passes the charset and would be normalised away by the URL,
    # aiming the request at a different path. Refused by name.
    if ($heldIdent -eq '.' -or $heldIdent -eq '..') { $heldIdent = '' }
    # Test-IdentifierShaped as a second gate, so a change to either shape rule
    # cannot silently make the halves disagree.
    if ((-not $heldIdent) -or (-not (Test-IdentifierShaped -Value $heldIdent)) -or (-not $heldInProgress)) {
        # The pre-existing path, unchanged and still silent.
        Reset-BlockCounter
        exit 0
    }

    # (W2255) A stride subagent is still running while this claim is held:
    # Exit-IfSubagentRunning, above, says why and how it is bounded.
    Exit-IfSubagentRunning -Ident $heldIdent -Clause 'still holds a claim'

    $heldBase = Resolve-StrideApiUrl
    $heldToken = Resolve-StrideApiToken
    if ((-not $heldBase) -or (-not $heldToken)) {
        Exit-PermitUndetermined -Why 'no API URL or token could be resolved'
    }

    # Same shape as the completion branch's call: -UseBasicParsing and NOT
    # -SkipHttpErrorCheck, which is 7.0+ and denylisted for 5.1 (D277), so a
    # non-2xx throws and is caught below. Carries forward the documented
    # divergence that this half has ONE timeout bound where the shell half has
    # two.
    $heldStatus = ''
    $heldExpiry = ''
    $heldCompletedBy = $null
    $heldHasCompletedBy = $false
    $heldIdentEcho = ''
    try {
        $heldResp = Invoke-WebRequest `
            -Uri "$heldBase/api/tasks/$heldIdent`?fields=status,claim_expires_at,completed_by_id" `
            -Headers @{ Authorization = "Bearer $heldToken" } `
            -UseBasicParsing -TimeoutSec 5 -MaximumRedirection 0 -ErrorAction Stop
        $heldStatusCode = [int]$heldResp.StatusCode
        $heldBody = [string]$heldResp.Content
    } catch {
        $heldThrown = 0
        try {
            if ($_.Exception.PSObject.Properties.Match('Response').Count -gt 0 -and
                $null -ne $_.Exception.Response) {
                $heldThrown = [int]$_.Exception.Response.StatusCode
            }
        } catch {
            $heldThrown = 0
        }
        # A 404 here is NOT state 1. State 1 is a statement about the Ready
        # queue, which this call never asks about. It means the pointer names
        # nothing this token can see, so no claim is held and the record is dead.
        if ($heldThrown -eq 404) {
            Reset-BlockCounter
            Exit-PermitUndetermined -Why 'the claimed task could not be found'
        }
        if ($heldThrown -ne 0) {
            Exit-PermitUndetermined -Why "the API answered $heldThrown"
        }
        Exit-PermitUndetermined -Why 'the API could not be reached, or the request timed out'
    }
    # No 404 arm here, deliberately -- without -SkipHttpErrorCheck every non-2xx
    # THROWS and is handled in the catch above. What IS reachable is a 2xx that
    # is not 200 (a 201, 202 or 204), which establishes nothing about a held
    # claim. The shell half permits the same shape at its own non-200 test, and
    # omitting this arm was a divergence rather than a simplification.
    if ($heldStatusCode -ne 200) {
        Exit-PermitUndetermined -Why "the API answered $heldStatusCode"
    }
    if (-not $heldBody) {
        Exit-PermitUndetermined -Why 'the API returned an empty body'
    }
    try {
        $heldDoc = $heldBody | ConvertFrom-Json -ErrorAction Stop
        $heldData = $heldDoc.data
        # Set-StrictMode -Version Latest makes reading an absent property a
        # terminating error, so every field is probed before it is read.
        # -is [string], not a bare cast: a NUMERIC identifier would satisfy the
        # cast and compare equal below, where the shell half's jq equality
        # refuses it. Same rule as the completion branch's own type check.
        if ($heldData.PSObject.Properties.Match('identifier').Count -gt 0 -and
            $heldData.identifier -is [string]) {
            $heldIdentEcho = [string]$heldData.identifier
        }
        if ($heldData.PSObject.Properties.Match('status').Count -gt 0) {
            $heldStatus = [string]$heldData.status
        }
        # ConvertFrom-Json on this half does NOT hand back the string the server
        # sent: it recognises the ISO-8601 shape and yields a [DateTime]. The
        # shell half compares the raw text, so taking only the string case here
        # left the expiry empty on every real response and permitted every held
        # claim -- the halves agreeing on the code and disagreeing on the
        # behaviour. Both types are handled, and a DateTime is rendered back to
        # the same fixed-width UTC text the shell half compares.
        if ($heldData.PSObject.Properties.Match('claim_expires_at').Count -gt 0) {
            if ($heldData.claim_expires_at -is [string]) {
                $heldExpiry = [string]$heldData.claim_expires_at
            } elseif ($heldData.claim_expires_at -is [DateTime]) {
                $heldExpiry = ([DateTime]$heldData.claim_expires_at).ToUniversalTime().ToString(
                    "yyyy-MM-ddTHH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            }
        }
        if ($heldData.PSObject.Properties.Match('completed_by_id').Count -gt 0) {
            $heldHasCompletedBy = $true
            $heldCompletedBy = $heldData.completed_by_id
        }
    } catch {
        Exit-PermitUndetermined -Why 'the claimed task response could not be parsed'
    }
    # The projection always carries id and identifier, so the answer can be
    # checked against the question. A gate that cannot say which task it is
    # refusing over must not refuse.
    if ($heldIdentEcho -cne $heldIdent) {
        Exit-PermitUndetermined -Why 'the API answered for a different task'
    }

    # THREE conditions, each separately load-bearing -- see the shell half for
    # the reasoning, which was verified against the server rather than assumed.
    if ($heldStatus -cne 'in_progress') {
        Reset-BlockCounter
        Exit-PermitUndetermined -Why 'the claimed task is no longer in progress'
    }
    if ($heldHasCompletedBy -and $null -ne $heldCompletedBy) {
        Reset-BlockCounter
        Exit-PermitUndetermined -Why 'the claimed task has already been completed'
    }
    # Fixed-width ISO-8601 UTC on both sides, compared ORDINALLY as text.
    # InvariantCulture and CompareOrdinal are both load-bearing: a th-TH host
    # renders the year as 2569 under the current culture, and PowerShell's own
    # -gt on strings is culture-aware, so either default would read every claim
    # as unexpired. The shell half compares the same two fixed-width strings.
    if ($heldExpiry -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z') {
        Reset-BlockCounter
        Exit-PermitUndetermined -Why 'the claimed task records no usable claim expiry'
    }
    $heldNow = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    if ([string]::CompareOrdinal($heldExpiry, $heldNow) -le 0) {
        Reset-BlockCounter
        Exit-PermitUndetermined -Why 'the claim on the task has expired'
    }

    # --- The SAME re-block budget, namespaced by fact rather than by file ---
    # The key is held:<IDENT>, not the bare identifier, so a session that burned
    # its budget refusing a held claim on W1 does not then find the budget spent
    # when it completes W1 and skip a real gate. One counter, one file, two keys.
    $heldKey = "held:$heldIdent"
    $heldCount = Get-BlockCount -Key $heldKey
    if (($heldCount + 1) -gt $MaxBlocks) {
        [Console]::Error.WriteLine("stride-stop-gate: already refused this stop $heldCount time(s) for $heldIdent")
        Exit-PermitUndetermined -Why 'the re-block budget for this held claim is spent'
    }
    # WRITE FIRST, AND PERMIT IF THE WRITE FAILS -- a block this gate cannot
    # count is a block it cannot bound, and an unbounded block wedges the
    # session.
    try {
        $heldDir = Split-Path -Parent $BlockCounterFile
        if (-not (Test-Path -LiteralPath $heldDir)) {
            New-Item -ItemType Directory -Path $heldDir -Force -ErrorAction Stop | Out-Null
        }
        Write-BlockCount -Line ("{0} {1}" -f $heldKey, ($heldCount + 1))
    } catch {
        Exit-PermitUndetermined -Why 'the block count could not be recorded, and an uncounted block cannot be bounded'
    }

    # The identifier named is the HELD task -- the one the agent must act on.
    Invoke-Block -Reason "Stride: this session cannot end yet. Task $heldIdent is still claimed by this session and was never completed. Complete it with the stride:stride-workflow skill, or release it with POST /api/tasks/$heldIdent/unclaim — either clears this gate. To stop anyway, stop again — this gate refuses at most $MaxBlocks time(s) for one held claim — or set STRIDE_ALLOW_STOP=1."
}

# --- AC6, plus every malformed-file case, in one rule ---
# Only the literal JSON boolean false proceeds.
# A file that does not parse records no completion and no review requirement,
# so it cannot establish state 2 — and on this half these paths used to exit 0
# in total SILENCE, which is the invisible stop the terminal states exist to
# eliminate. Parse, type, and value are three separate questions.
$loop = $null
try {
    $loop = (Get-Content -LiteralPath $LoopStateFile -Raw -ErrorAction Stop) | ConvertFrom-Json
} catch {
    Reset-BlockCounter
    Exit-PermitUndetermined -Why 'the loop-state file could not be parsed'
}
# A value that PARSED but is not an object — an array, a bare string, a number,
# a boolean — reports the same reason bash does. Only a genuine ConvertFrom-Json
# failure is "could not be parsed": `[1,2,3]` parses perfectly well, and calling
# that a parse failure made the two halves give different reasons for the same
# file, which is the divergence family this gate keeps producing.
if ($null -eq $loop -or $loop -isnot [PSCustomObject]) {
    Reset-BlockCounter
    Exit-PermitUndetermined -Why 'the loop-state file records no usable needs_review'
}
if ($loop.PSObject.Properties.Match('needs_review').Count -eq 0 -or
    $loop.needs_review -isnot [bool]) {
    Reset-BlockCounter
    Exit-PermitUndetermined -Why 'the loop-state file records no usable needs_review'
}
if ($loop.needs_review -ne $false) {
    Reset-BlockCounter
    # Decided by the completion record alone; no API call is needed to
    # establish state 2, so this precedes the network leg.
    Exit-PermitState -State '2 (the completed task needs human review)'
}

$completedIdent = ''
if ($loop.PSObject.Properties.Match('identifier').Count -gt 0) {
    $completedIdent = [string]$loop.identifier
}
if (-not (Test-IdentifierShaped -Value $completedIdent)) {
    Exit-PermitUndetermined -Why 'the completed identifier is missing or not identifier-shaped'
}

# (W3324) A stride subagent still running after a completion — a dispatcher's
# stride:task-runner above all — is the agent waiting for its own work. The
# same check, window and record as the held-claim branch, after state 2 and
# before the network leg, so a deferred stop makes no API call and spends none
# of the re-block budget.
Exit-IfSubagentRunning -Ident $completedIdent -Clause 'completed with no claim after it'

# --- The network leg, reached only when the local evidence already says block ---

$apiBase = Resolve-StrideApiUrl
$token = Resolve-StrideApiToken
if (-not $apiBase -or -not $token) { Exit-PermitUndetermined -Why 'no API URL or token could be resolved' }

# --- AC7 ---
# -UseBasicParsing and NOT -SkipHttpErrorCheck: that parameter is 7.0+ and is
# denylisted for 5.1 compatibility (D277), so a non-2xx THROWS on both hosts
# and is caught below, which is the permit path anyway.
#
# -MaximumRedirection 0 because this request carries a Bearer token and Windows
# PowerShell 5.1 -- the runtime this file targets -- PRESERVES the Authorization
# header across redirects, including cross-origin ones; header stripping arrived
# only in PowerShell 6. Without it a 302 from the configured host replays the
# user's token to a host of the redirector's choosing. curl is invoked without
# -L on the other half, so following redirects here was also a divergence in
# exactly the token-containment property this gate is required to hold. A 3xx
# now throws into the catch and permits, matching curl.
# (W3324) The session's skip list rides on the request as exclude=, as the
# ready wait sends it: only when the file exists, only the helper's validated
# output, and only identifiers and commas, or nothing. The helper is
# dot-sourced at script scope (inside a function its functions would vanish on
# return) and pointed at this gate's own file, so both halves read one list.
$skipLoaded = $false
$excl = ''
if (Test-Path -LiteralPath $SkipFilePath -PathType Leaf) {
    try {
        . (Join-Path $PSScriptRoot 'stride-skip-list.ps1')
        $SkipFile = $SkipFilePath
        $skipLoaded = $true
        $excl = [string](Format-SkipExclude)
    } catch {
        $excl = ''
    }
    if ($excl -cnotmatch '\A[A-Za-z0-9,]*\z') { $excl = '' }
}

# Get-NextResponse makes the one request and returns its status and body; a
# thrown non-2xx is recovered into Code, with Code 0 meaning no answer at all.
function Get-NextResponse {
    param([string]$Path)
    try {
        $r = Invoke-WebRequest -Uri "$apiBase$Path" `
            -Headers @{ Authorization = "Bearer $token" } `
            -UseBasicParsing -TimeoutSec 5 -MaximumRedirection 0 -ErrorAction Stop
        return [pscustomobject]@{ Code = [int]$r.StatusCode; Body = [string]$r.Content; Thrown = $false }
    } catch {
        # Transport failure, DNS failure, timeout, and every non-2xx status land
        # here on this half, because a non-2xx throws. The status is recovered
        # from the exception where possible.
        $thrownCode = 0
        try {
            if ($_.Exception.PSObject.Properties.Match('Response').Count -gt 0 -and
                $null -ne $_.Exception.Response) {
                $thrownCode = [int]$_.Exception.Response.StatusCode
            }
        } catch {
            $thrownCode = 0
        }
        return [pscustomobject]@{ Code = $thrownCode; Body = ''; Thrown = $true }
    }
}

$nextPath = '/api/tasks/next?response_view=slim'
if ($excl) { $nextPath = $nextPath + '&exclude=' + $excl }
$next = Get-NextResponse -Path $nextPath
# A server that refuses exclude= (422) is asked once more without it; the
# whole-list check below still keeps a skipped task from being named.
if ($excl -and $next.Thrown -and $next.Code -eq 422) {
    $next = Get-NextResponse -Path '/api/tasks/next?response_view=slim'
}
if ($next.Thrown) {
    # An empty Ready column answers 404, which IS state 1 — only a genuinely
    # unknown outcome is reported as undetermined.
    if ($next.Code -eq 404) {
        Exit-PermitState -State '1 (no claimable task remains)'
    }
    if ($next.Code -ne 0) {
        Exit-PermitUndetermined -Why "the API answered $($next.Code)"
    }
    Exit-PermitUndetermined -Why 'the API could not be reached, or the request timed out'
}
$statusCode = $next.Code
$body = $next.Body

# No 404 arm here, deliberately. Without -SkipHttpErrorCheck (7.0+, denylisted
# for 5.1 by D277) every non-2xx THROWS, so a 404 is handled in the catch above
# and an arm for it on this path would be unreachable code pretending to be a
# permit path. What IS reachable here is a 2xx that is not 200 — a 201, 202 or
# 204 — which establishes nothing about a claimable task.
if ($statusCode -ne 200) { Exit-PermitUndetermined -Why "the API answered $statusCode" }
if (-not $body) { Exit-PermitUndetermined -Why 'the API returned an empty body' }

$parsed = $null
try { $parsed = $body | ConvertFrom-Json } catch { Exit-PermitUndetermined -Why 'the API response could not be parsed' }
# A 200 carrying no usable identifier is the other shape of state 1.
if ($null -eq $parsed -or $parsed -isnot [PSCustomObject]) { Exit-PermitUndetermined -Why 'the API response was not an object' }
if ($parsed.PSObject.Properties.Match('data').Count -eq 0) { Exit-PermitState -State '1 (no claimable task remains)' }
$data = $parsed.data
if ($null -eq $data -or $data -isnot [PSCustomObject]) { Exit-PermitState -State '1 (no claimable task remains)' }
if ($data.PSObject.Properties.Match('identifier').Count -eq 0) { Exit-PermitState -State '1 (no claimable task remains)' }
if ($data.identifier -isnot [string]) { Exit-PermitState -State '1 (no claimable task remains)' }

$nextIdent = [string]$data.identifier

# An EMPTY identifier is state 1, not undetermined. The bash twin reaches that
# verdict at its `[ -n "$NEXT_IDENT" ]` test, while this half used to fall
# through to the identifier-shape check below, where an empty string fails and
# reports undetermined — the same wire response yielding a different SANCTIONED
# STATE on the two halves, which is worse than either answer alone. A 200
# carrying an empty identifier means the queue offered nothing, which is state 1
# by definition; the shape check below exists for a non-empty value that is not
# identifier-shaped.
if ($nextIdent.Length -eq 0) { Exit-PermitState -State '1 (no claimable task remains)' }

# The only server-controlled string that reaches the block message, so it is
# refused rather than sanitised — a second line of defence for AC8.
if (-not (Test-IdentifierShaped -Value $nextIdent)) {
    Exit-PermitUndetermined -Why 'the next task identifier is not identifier-shaped'
}

# (W3324) Never name a skipped task claimable. An older server ignores
# exclude=, and exclude= carries only the 50 most recent entries, so the answer
# is checked against the whole live list. Before the re-block guard, so it
# spends none of the budget.
if ($skipLoaded) {
    $nextUp = $nextIdent.ToUpperInvariant()
    $skipHit = $false
    try {
        foreach ($skipEntry in @(Get-SkipLive)) { if ($skipEntry.Id -ceq $nextUp) { $skipHit = $true } }
    } catch {
        $skipHit = $false
    }
    if ($skipHit) {
        Exit-PermitState -State "1 (no claimable task remains outside this session's skip list)"
    }
}

# --- The re-block guard ---
$count = Get-BlockCount -Key $completedIdent
if (($count + 1) -gt $MaxBlocks) {
    # PERMIT, and deliberately do NOT delete the counter. Deleting it here made
    # the budget per-counter-lifetime instead of per-completion: the next stop
    # started from zero and the cycle ran 2,2,0,2,2,0 forever, so every later
    # session paid two more blocks for the same stale completion. Leaving the
    # spent record makes "at most N refusals for ONE unfollowed completion"
    # true as written. It is still cleared at the two events that genuinely end
    # this completion's life — the loop-state file disappearing, or its
    # identifier changing — both handled above.
    [Console]::Error.WriteLine("stride-stop-gate: already refused this stop $count time(s) for $completedIdent")
    Exit-PermitUndetermined -Why 'the re-block budget for this completion is spent'
}

# WRITE FIRST, AND PERMIT IF THE WRITE FAILS. The order is load-bearing: a
# block this gate cannot count is a block it cannot bound, and an unbounded
# block wedges the session. This guard exists because wedging is worse than
# missing a gate, so its own failure must resolve on the missing-a-gate side.
try {
    if (-not (Test-Path -LiteralPath $StrideDir)) {
        New-Item -ItemType Directory -Force -Path $StrideDir -ErrorAction Stop | Out-Null
    }
    Write-BlockCount -Line ("{0} {1}" -f $completedIdent, ($count + 1))
} catch {
    Exit-PermitUndetermined -Why 'the block count could not be recorded, and an uncounted block cannot be bounded'
}

# --- AC1 + AC2 ---
# The identifier named is the CLAIMABLE task from /api/tasks/next, never the
# loop-state file's identifier, which names the task just COMPLETED.
Invoke-Block -Reason ("Stride: this session cannot end yet. The last completed task recorded no review requirement, and Stride's Ready column still has a claimable task: {0}. Claim it with the stride:stride-workflow skill, which clears this gate. To stop anyway, stop again — this gate refuses at most {1} time(s) for one unfollowed completion — or set STRIDE_ALLOW_STOP=1." -f $nextIdent, $MaxBlocks)
