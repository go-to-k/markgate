#!/bin/bash
# PostToolUse hook: run `go vet ./...` after an agent edits a .go file.
#
# Dogfoods markgate itself to skip the vet run when repo state has not
# changed since the last successful vet. Runs markgate via `go run
# ./cmd/markgate` so the hook always reflects current source — no
# global install needed, no stale-binary problem. Go's content-based
# build cache keeps steady-state invocations well under 0.1s; only
# the first compile after `go clean -cache` is slow (~2-3s).
#
# On vet failure, prints the report to stderr and exits 2 so Claude
# Code surfaces it as blocking feedback (and Claude sees the
# diagnostic). On non-.go edits or clean vet, exits 0 silently.
#
# Input (stdin): the tool-use JSON from Claude Code or Codex. Claude's
# Edit/Write carry one .tool_input.file_path; Codex's apply_patch carries
# the patch text in .tool_input.command, which can touch several files
# (`*** Update File: <p>`, `*** Add File: <p>`, `*** Delete File: <p>`,
# `*** Move to: <p>`), so every path in it is considered.
set -u
input=$(cat)
file=$(printf '%s' "$input" | jq -r '
  .tool_input.file_path // empty,
  (.tool_input.command // "" | strings | split("\n")[]
    | capture("^\\s*\\*\\*\\* (?:(?:Update|Add|Delete) File|Move to):\\s*(?<p>.*)$").p
    | sub("\\s+$"; ""))
' 2>/dev/null | grep -m1 '\.go$')
[ -n "$file" ] || exit 0

# Claude Code exports CLAUDE_PROJECT_DIR; Codex does not, so fall back to
# the repo holding the session's cwd (both clients send .cwd).
project_dir=${CLAUDE_PROJECT_DIR:-}
if [ -z "$project_dir" ]; then
  cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
  project_dir=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null || echo .)
fi
cd "$project_dir" || exit 0

if ! go run ./cmd/markgate run hook-vet -- go vet ./... 1>&2; then
  printf '[markgate hook] go vet or markgate failed after editing %s\n' "$file" >&2
  exit 2
fi
exit 0
