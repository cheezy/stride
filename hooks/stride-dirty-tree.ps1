# stride-dirty-tree.ps1 — PowerShell twin of stride-dirty-tree.sh. Is the
# working tree clean enough to dispatch a task?
#
# Usage:
#   stride-dirty-tree.ps1 [directory]
#
# Same output lines and exit codes as hooks/stride-dirty-tree.sh — see that
# file's header for the full contract table. In short: 0 and nothing when the
# tree is clean; 1 and one repo-relative path per line (at most 20, then
# `... +N more`) when `git status --porcelain --untracked-files=all` lists
# anything but Stride's own state (a modified root .stride.md, an untracked
# root hook state file); 2 and one message line when the directory is not
# inside a git work tree, git is missing, or the arguments are bad; 3 and
# `stride-dirty-tree: git status failed` when git cannot read the status of a
# work tree, so dirty or not is unknown. An empty directory argument means
# the working directory, as in the .sh twin.
#
# PATHS ONLY, never file contents: an uncommitted file may hold a secret. It
# never commits, stashes, resets, checks out or cleans anything. Each printed
# path has its C0 and C1 controls (U+0000-U+001F, U+007F-U+009F) and its
# Unicode direction marks and overrides (U+200E, U+200F, U+202A-U+202E,
# U+2066-U+2069) replaced with `?`, exactly as the .sh twin does.
#
# Windows PowerShell 5.1 compatible.

$DirtyUsage = 'usage: stride-dirty-tree.sh [directory]'
$DirtyNotRepo = 'stride-dirty-tree: not a git work tree'
$DirtyStatusFailed = 'stride-dirty-tree: git status failed'
$DirtyMaxPaths = 20
# C0 and C1 controls, DEL, and the Unicode direction marks and overrides.
$DirtyNeutralise = '[\x00-\x1F\x7F-\x9F\u200E\u200F\u202A-\u202E\u2066-\u2069]'
$DirtyStrideState = @(
    '??:.stride-env-cache', '??:.stride-changed-files.json',
    '??:.stride-diff-upload-state', '??:.stride-dirty-baseline',
    ' M:.stride.md', 'M :.stride.md', 'MM:.stride.md'
)

function Exit-DirtyLine {
    param([string]$Line, [int]$Code)
    [Console]::Out.WriteLine($Line)
    [Console]::Out.Flush()
    exit $Code
}

# Quote one argument for ProcessStartInfo.Arguments by the CommandLineToArgvW
# rules .NET parses it with on every platform: a run of backslashes is doubled
# when a quote or the end of the argument follows it, and each quote is
# escaped. Without this a directory ending in a backslash (a drive root such
# as C:\) would escape its own closing quote and merge with the next argument.
function ConvertTo-DirtyArg {
    param([string]$Value)
    $quote = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m) ($m.Groups[1].Value * 2) + '\"'
    }
    $tail = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m) $m.Groups[1].Value * 2
    }
    $escaped = [regex]::Replace($Value, '(\\*)"', $quote)
    $escaped = [regex]::Replace($escaped, '(\\+)$', $tail)
    return '"' + $escaped + '"'
}

# Run git with the arguments given and return @{ Code; Out }, reading stdout
# as UTF-8 so a non-ASCII path survives, and never through the console's
# own decoding, which would mangle -z's NUL separators on Windows PowerShell.
function Invoke-DirtyGit {
    param([string]$Dir, [string[]]$GitArgs)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $DirtyGit
    $quoted = @('-C', $Dir) + $GitArgs | ForEach-Object { ConvertTo-DirtyArg $_ }
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return @{ Code = -1; Out = '' }
    }
    $errTask = $proc.StandardError.ReadToEndAsync()
    $out = $proc.StandardOutput.ReadToEnd()
    $proc.WaitForExit()
    [void]$errTask.Result
    return @{ Code = $proc.ExitCode; Out = $out }
}

if ($args.Count -gt 1) { Exit-DirtyLine $DirtyUsage 2 }
$Dir = '.'
if ($args.Count -eq 1) {
    $Dir = [string]$args[0]
    if ($Dir.StartsWith('-')) { Exit-DirtyLine $DirtyUsage 2 }
    if ($Dir -eq '') { $Dir = '.' }
}
if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { Exit-DirtyLine $DirtyNotRepo 2 }
$Dir = (Resolve-Path -LiteralPath $Dir).ProviderPath

# git's absolute path from PATH: a bare 'git' lets .NET try the working
# directory first, where a project could hold a git or git.exe of its own.
$DirtyGit = Get-Command git -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1 -ExpandProperty Source
if (-not $DirtyGit) { Exit-DirtyLine $DirtyNotRepo 2 }
$inside = Invoke-DirtyGit $Dir @('rev-parse', '--is-inside-work-tree')
if ($inside.Code -ne 0 -or $inside.Out.Trim() -cne 'true') { Exit-DirtyLine $DirtyNotRepo 2 }

# -z keeps every path whole: no quoting, no splitting on spaces.
$status = Invoke-DirtyGit $Dir @('status', '--porcelain=v1', '-z', '--untracked-files=all')
if ($status.Code -ne 0) { Exit-DirtyLine $DirtyStatusFailed 3 }

$entries = $status.Out.Split([char]0)
$count = 0
$skipNext = $false
$listed = New-Object System.Collections.Generic.List[string]
foreach ($entry in $entries) {
    if ($entry.Length -eq 0) { continue }
    if ($skipNext) {
        # The source path of a rename or copy: the new path was already named.
        $skipNext = $false
        continue
    }
    $xy = $entry.Substring(0, [Math]::Min(2, $entry.Length))
    $path = ''
    if ($entry.Length -gt 3) { $path = $entry.Substring(3) }
    if ($xy -cmatch '^(R|C)' -or $xy -cmatch '^.(R|C)$') { $skipNext = $true }
    if ($DirtyStrideState -ccontains ($xy + ':' + $path)) { continue }
    if ($xy -ceq '??' -and $path.StartsWith('.stride/', [System.StringComparison]::Ordinal)) { continue }
    $count++
    if ($count -gt $DirtyMaxPaths) { continue }
    $listed.Add([regex]::Replace($path, $DirtyNeutralise, '?'))
}

if ($count -eq 0) { [Console]::Out.Flush(); exit 0 }
foreach ($line in $listed) { [Console]::Out.WriteLine($line) }
if ($count -gt $DirtyMaxPaths) { [Console]::Out.WriteLine(('... +{0} more' -f ($count - $DirtyMaxPaths))) }
[Console]::Out.Flush()
exit 1
