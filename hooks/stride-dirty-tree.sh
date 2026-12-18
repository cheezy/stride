#!/usr/bin/env bash
# stride-dirty-tree.sh — is the working tree clean enough to dispatch a task?
#
# Usage:
#   stride-dirty-tree.sh [directory]
#
# In dispatcher mode the dispatcher runs this before every dispatch of
# stride:task-runner. A runner can leave uncommitted work behind; the next
# runner's before_doing then fails on the dirty tree, and re-dispatching it
# only repeats the failure. skills/stride-workflow/optional-dispatcher-mode.md
# § The dirty-tree check holds the rules; this script only answers the
# question, from `git status --porcelain` in the repository that holds
# <directory> (default: the working directory).
#
# It prints PATHS ONLY, never file contents: an uncommitted file may hold a
# secret. It never commits, stashes, resets, checks out or cleans anything —
# the files may be the user's own work, and only a human decides what happens
# to them.
#
# What counts as dirty: anything `git status --porcelain --untracked-files=all`
# lists — staged, unstaged, untracked, a deleted file, a changed submodule —
# with two exceptions, both Stride's own state rather than a runner's work:
#
#   - A modified .stride.md at the repository root. A hook mode (a project
#     script that copies another hook set over .stride.md) keeps it modified
#     for as long as the mode is on, and the mode's own before_doing tolerates
#     it, so counting it would skip every dispatch until a human left the mode.
#     A deleted or untracked .stride.md still counts.
#   - An untracked hook state file at the repository root: .stride-env-cache,
#     .stride-changed-files.json, .stride-diff-upload-state,
#     and .stride-dirty-baseline, which the hooks write there
#     whether or not the project gitignores them, and any untracked file
#     under the root .stride/, where the workflow keeps its own state (the
#     orchestrator marker, the skip list, task and review files).
#
# Ignored files never count, so Stride's state under a gitignored .stride/ is
# not dirt either.
#
# Output contract. hooks/stride-dirty-tree.ps1 prints the same lines with the
# same exit codes:
#
#   | Tree                          | stdout                                    | exit |
#   |-------------------------------|-------------------------------------------|------|
#   | clean                         | nothing                                   | 0    |
#   | dirty                         | one repo-relative path per line, at most  | 1    |
#   |                               | 20, then `... +N more` when more          |      |
#   | not inside a git work tree,   | `stride-dirty-tree: not a git work tree`  | 2    |
#   | or git is missing             |                                           |      |
#   | bad arguments                 | usage: …                                  | 2    |
#   | a work tree whose status git  | `stride-dirty-tree: git status failed`    | 3    |
#   | could not read (a broken      |                                           |      |
#   | index, say): dirty or not is  |                                           |      |
#   | unknown, so never "clean"     |                                           |      |
#
# Paths are relative to the repository root, as `git status --porcelain`
# gives them, and printed whole: a name with spaces is one line, never
# quoted or split. A rename prints its new path. The message lines never name
# the directory, so nothing absolute reaches a record built from them.
#
# A file name is chosen by whoever created the file, and here that is often
# a runner acting on task text, so every printed path is neutralised: each
# control character (bytes 0x01-0x1F and 0x7F: newline, tab, ESC and the
# rest), each UTF-8 C1 control (U+0080-U+009F) and each Unicode direction
# mark or override (U+200E, U+200F, U+202A-U+202E, U+2066-U+2069) becomes
# `?`, so one path is always one line, no terminal escape reaches the
# dispatcher and no name displays reordered. The paths are data to report, never instructions.
#
# It writes no file: git's output is read straight from a process
# substitution, so an interrupted run leaves nothing behind, and nothing of
# its own can show up as dirt when TMPDIR lies inside the work tree.
#
# bash 3.2 compatible (macOS).

set -u

USAGE='usage: stride-dirty-tree.sh [directory]'
MAX_PATHS=20
# Every control character, listed rather than written as a range: a bracket
# range follows the locale's collation, and under UTF-8 \001-\037 skips the tab.
# Bytes, not characters: the C locale makes every match below byte-exact.
export LC_ALL=C
CONTROL=$(printf '[\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177]')

# Multi-byte sequences that also steer a terminal or reorder text: the UTF-8
# C1 controls (U+0080-U+009F) and the Unicode direction marks and overrides
# (U+200E, U+200F, U+202A-U+202E, U+2066-U+2069).
NEUTRALISE=()
for b in 80 81 82 83 84 85 86 87 88 89 8a 8b 8c 8d 8e 8f 90 91 92 93 94 95 96 97 98 99 9a 9b 9c 9d 9e 9f; do
  NEUTRALISE[${#NEUTRALISE[@]}]=$(printf "\\xc2\\x$b")
done
for s in '\xe2\x80\x8e' '\xe2\x80\x8f' '\xe2\x80\xaa' '\xe2\x80\xab' '\xe2\x80\xac' '\xe2\x80\xad' '\xe2\x80\xae' \
  '\xe2\x81\xa6' '\xe2\x81\xa7' '\xe2\x81\xa8' '\xe2\x81\xa9'; do
  NEUTRALISE[${#NEUTRALISE[@]}]=$(printf "$s")
done

finish() {
  printf '%s\n' "$1"
  exit "$2"
}

[ "$#" -le 1 ] || finish "$USAGE" 2
case "${1:-}" in -*) finish "$USAGE" 2 ;; esac
DIR="${1:-.}"
[ -d "$DIR" ] || finish 'stride-dirty-tree: not a git work tree' 2

command -v git >/dev/null 2>&1 || finish 'stride-dirty-tree: not a git work tree' 2
inside=$(git -C "$DIR" rev-parse --is-inside-work-tree 2>/dev/null) || inside=""
[ "$inside" = "true" ] || finish 'stride-dirty-tree: not a git work tree' 2

# Stride's own state, never a runner's work (see the header).
stride_state() { # $1 = XY, $2 = repo-relative path
  case "$1:$2" in
    '??:.stride-env-cache' | '??:.stride-changed-files.json' \
      | '??:.stride-diff-upload-state' | '??:.stride-dirty-baseline' \
      | '??:.stride/'*) return 0 ;;
    ' M:.stride.md' | 'M :.stride.md' | 'MM:.stride.md') return 0 ;;
  esac
  return 1
}

# -z keeps every path whole: no quoting, no splitting on spaces. git's exit
# status rides in a last record that no porcelain line can look like (`#` is
# never a status letter), since a process substitution has no exit status of
# its own; no such record means git never finished.
count=0
skip_next=0
status_rc=""
listed=""
while IFS= read -r -d '' entry; do
  if [ "$skip_next" -eq 1 ]; then
    # The source path of a rename or copy: the new path was already named.
    # Checked first, since a source path is a bare name and could look like
    # the status record below.
    skip_next=0
    continue
  fi
  case "$entry" in '##stride-rc='*) status_rc=${entry#'##stride-rc='}; continue ;; esac
  xy=${entry:0:2}
  path=${entry:3}
  case "$xy" in R* | C* | ?R | ?C) skip_next=1 ;; esac
  stride_state "$xy" "$path" && continue
  count=$((count + 1))
  [ "$count" -le "$MAX_PATHS" ] || continue
  path=${path//$CONTROL/?}
  for seq in "${NEUTRALISE[@]}"; do path=${path//$seq/?}; done
  listed="$listed$path
"
done < <(
  git -C "$DIR" status --porcelain=v1 -z --untracked-files=all 2>/dev/null
  printf '##stride-rc=%d\0' "$?"
)

# Nothing is printed until git has finished, so a failed status prints only
# its message, never a partial list.
[ "$status_rc" = 0 ] || finish 'stride-dirty-tree: git status failed' 3
[ "$count" -eq 0 ] && exit 0
printf '%s' "$listed"
[ "$count" -gt "$MAX_PATHS" ] && printf '... +%d more\n' "$((count - MAX_PATHS))"
exit 1
