#!/bin/bash
# PreToolUse hook: run the full E2E verification before `gh pr merge`.
#
# Dogfoods markgate itself: the script is wrapped in `markgate run` so
# unchanged repos skip the run entirely (~0.1s skip), and a real run
# only happens when the source has changed since the last successful
# E2E pass. The marker key is `hook-e2e-pre-merge`, scoped under
# `.git/markgate/` (default state-dir, git-ignored).
#
# Triggers on Bash invocations that run `gh pr merge` anywhere in the
# command (also `gh -R o/r pr merge`, a gh alias for it, and `gh api` on
# a pull's merge endpoint), with the same normalization as
# guard-main-branch.sh (lib/command-scan.sh). On test failure, or when
# the run exceeds its time budget, prints a summary to stderr and exits
# 2 so the client surfaces it as blocking feedback. On unmatched
# commands or a clean E2E (incl. cached skip), exits 0 silently.
#
# Time budget: a client that times a hook out lets the tool call
# through (Codex documents this for PreToolUse; Claude Code treats a
# timeout as a non-blocking error), so a run must never reach the hook
# timeout. Both configs set it explicitly to 600s; the E2E run is
# killed at MARKGATE_E2E_BUDGET_SEC (default 300s, a full run takes
# ~25s) and the merge is refused instead.
#
# Input (stdin): the tool-use JSON from Claude Code or Codex; we need
# .tool_input.command.

set -u
input=$(cat)
command=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')

# shellcheck source=lib/command-scan.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/command-scan.sh"

views=$(printf '%s' "$command" | cmd_views)
if ! printf '%s' "$views" | cmd_match "gh|${CS_DYN_PROG}"; then
  exit 0
fi

S=$CS_S
X=$CS_X
gh_prog="${CS_B}${CS_P_PREFIX}gh"
# Flags gh accepts before or between `pr` and `merge`; only -R/--repo
# takes a separate value there.
gh_opts="(${S}+(-R${S}*${X}|--repo(=${X}|${S}+${X})|--?[A-Za-z][A-Za-z0-9-]*(=${X})?))*"
# gh aliases: one that expands to a shell command, to `pr merge` or to
# `api` counts as the merge itself; one that expands to `pr ...` stands
# in for `pr` (`gh alias set p pr` then `gh p merge`). Dotted names are
# escaped for the ERE.
gh_alias_list=$(gh alias list 2>/dev/null)
gh_aliases=$(printf '%s\n' "$gh_alias_list" | awk -F': ' '
  $1 ~ /^[A-Za-z0-9._-]+$/ && ($2 ~ /^[[:space:]]*!/ || $2 ~ /(^|[[:space:]])pr[[:space:]]+(.*[[:space:]])?merge([[:space:]]|$)/ || $2 ~ /^[[:space:]]*api([[:space:]]|$)/) {
    n = $1; gsub(/\./, "\\.", n); printf "|%s", n }')
gh_pr_aliases=$(printf '%s\n' "$gh_alias_list" | awk -F': ' '
  $1 ~ /^[A-Za-z0-9._-]+$/ && $2 ~ /^[[:space:]]*pr([[:space:]]|$)/ { n = $1; gsub(/\./, "\\.", n); printf "|%s", n }')
pr_merge="(pr${gh_pr_aliases})${gh_opts}${S}+merge${CS_END}"
match=
for re in \
  "${gh_prog}${gh_opts}${S}+${pr_merge}" \
  "${gh_prog}${gh_opts}${S}+api${CS_END}.*(pulls/[^;&|]*/merge|mergePullRequest)" \
  "${CS_DYN_PROG}[^;&|]*${CS_B}${pr_merge}" \
  "${gh_prog}${gh_opts}${S}+([^-[:space:];&|()<>][^[:space:];&|()<>]*)?[\$\`]" \
  "${gh_prog}${gh_opts}${S}+pr${gh_opts}${S}+([^-[:space:];&|()<>][^[:space:];&|()<>]*)?[\$\`]" \
  "${gh_prog}${S}+[^;&|]*([\$<]\(|\`)[^;&|]*${CS_B}merge${CS_END}" \
  "${gh_prog}${gh_opts}${S}+alias${S}+set${S}[^;&|]*(${CS_B}pr[[:space:]_]+merge${CS_END}|[[:space:]_]!)" \
  ${gh_aliases:+"${gh_prog}${gh_opts}${S}+(${gh_aliases#|})${CS_END}"}; do
  if printf '%s' "$views" | cmd_match "$re"; then match=1; break; fi
done
# A GraphQL mutation can span lines or come in on stdin from a heredoc
# (`gh api graphql --input - <<EOF`), which the views drop as data; so
# `gh api` in the views plus mergePullRequest anywhere in the raw text.
if [ -z "$match" ] && printf '%s' "$views" | cmd_match "${gh_prog}${gh_opts}${S}+api${CS_END}" &&
    printf '%s' "$command" | tr '\n' ' ' | cmd_match 'mergePullRequest'; then
  match=1
fi
[ -n "$match" ] || exit 0

# Claude Code exports CLAUDE_PROJECT_DIR; Codex does not, so fall back to
# the repo holding the session's cwd (both clients send .cwd).
project_dir=${CLAUDE_PROJECT_DIR:-}
if [ -z "$project_dir" ]; then
  cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
  project_dir=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null || echo .)
fi
cd "$project_dir" || exit 0

budget=${MARKGATE_E2E_BUDGET_SEC:-300}
# Job control gives the run its own process group, so the watchdog can
# stop `go run`, markgate and e2e.sh together.
set -m
go run ./cmd/markgate run hook-e2e-pre-merge -- \
  bash .claude/scripts/e2e.sh 1>&2 &
run=$!
set +m
# The watchdog fires once, after the budget: it records that it fired,
# sends TERM to the run's process group, then KILL after a short grace
# so a run that ignores TERM still ends. Its stdio is detached so a
# leftover sleep cannot hold the client's pipe open.
fired=$(mktemp -d "${TMPDIR:-/tmp}/markgate-e2e-wd.XXXXXX")
( trap 'kill "$s" 2>/dev/null; exit 0' TERM
  sleep "$budget" & s=$!
  wait "$s"
  trap - TERM
  : > "$fired/fired"
  kill -TERM -- "-$run" 2>/dev/null
  sleep 3
  kill -KILL -- "-$run" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
watchdog=$!
# The run is in its own process group, so a client that kills this hook
# (a cancel) would leave it running unbounded; take it down too.
# TERM first, then KILL from a detached helper, since this hook may not
# outlive the cancel long enough to wait out the grace itself.
trap 'kill -TERM -- "-$run" "$watchdog" 2>/dev/null
  ( sleep 3; kill -KILL -- "-$run" ) </dev/null >/dev/null 2>&1 &
  rm -rf "$fired"; exit 2' INT TERM HUP
wait "$run"
rc=$?
kill "$watchdog" 2>/dev/null
if [ -e "$fired/fired" ]; then
  kill -KILL -- "-$run" 2>/dev/null
  rm -rf "$fired"
  printf '\n[markgate hook] E2E suite did not finish within %ss before `%s`; refusing the merge.\n' "$budget" "$command" >&2
  exit 2
fi
rm -rf "$fired"
if [ "$rc" != 0 ]; then
  printf '\n[markgate hook] E2E suite failed before `%s`. ' "$command" >&2
  printf 'Fix the failures above (or rerun the e2e skill) before merging.\n' >&2
  exit 2
fi
exit 0
