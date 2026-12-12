#!/usr/bin/env bash
# Checks that the Claude Code and Codex wiring of this repo have not
# drifted apart (see "Shared layout" in AGENTS.md).
#
# Usage: bash .claude/scripts/agent-parity.sh
# Exit code = number of failures.

set -u
cd "$(git rev-parse --show-toplevel)" || exit 1

FAIL=0
fail() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; }
pass() { printf '  PASS  %s\n' "$1"; }

# Hook scripts that are deliberately wired for Claude Code only, one
# "<event> <script>" per line. Each needs its reason in AGENTS.md.
CLAUDE_ONLY_HOOKS=""

# The tool name each Claude matcher term maps to under Codex. Codex has
# one edit tool, apply_patch, in place of Edit / Write.
codex_tool_for() {
  case "$1" in
    Edit|Write|MultiEdit) echo apply_patch ;;
    *) echo "$1" ;;
  esac
}

echo "=== instructions ==="
if [ -f AGENTS.md ] && [ "$(cat CLAUDE.md 2>/dev/null)" = "@AGENTS.md" ]; then
  pass "AGENTS.md, with CLAUDE.md as an @AGENTS.md shim"
else
  fail "AGENTS.md must hold the instructions and CLAUDE.md must contain only @AGENTS.md"
fi

echo "=== skills ==="
if [ -L .claude/skills ] && [ "$(readlink .claude/skills)" = "../.agents/skills" ]; then
  pass ".claude/skills -> ../.agents/skills"
else
  fail ".claude/skills must be a symlink to ../.agents/skills"
fi
for skill in .agents/skills/*/; do
  name=$(basename "$skill")
  if grep -qx "name: $name" "$skill/SKILL.md" 2>/dev/null; then
    pass "skill $name"
  else
    fail "skill $name: SKILL.md missing or its name: differs from the directory"
  fi
done

echo "=== agents ==="
if [ -d .claude/agents ]; then
  fail ".claude/agents exists: add a generator for .codex/agents/*.toml and extend this check"
else
  pass "no custom agents to mirror"
fi

echo "=== hooks ==="
claude_pairs=$(jq -r '.hooks | to_entries[] | .key as $ev | .value[] | (.matcher // "") as $m | .hooks[]
  | "\($ev)\t\($m)\t\(.command | capture("(?<p>\\.claude/hooks/[^\" ]+)").p)"' .claude/settings.json)
codex_pairs=$(jq -r '.hooks | to_entries[] | .key as $ev | .value[] | (.matcher // "") as $m | .hooks[]
  | "\($ev)\t\($m)\t\(.command | capture("(?<p>\\.claude/hooks/[^\" ]+)").p)"' .codex/hooks.json)
[ -n "$claude_pairs" ] || fail "no hooks parsed from .claude/settings.json"

while IFS=$'\t' read -r event matcher script; do
  [ -n "$event" ] || continue
  if printf '%s\n' "$CLAUDE_ONLY_HOOKS" | grep -qxF "$event $script"; then
    pass "$event $script (Claude-only, listed)"
    continue
  fi
  codex_matchers=$(printf '%s\n' "$codex_pairs" | awk -F'\t' -v e="$event" -v s="$script" '$1==e && $3==s {print $2}')
  if [ -z "$codex_matchers" ]; then
    fail "$event $script is wired for Claude but not in .codex/hooks.json"
    continue
  fi
  ok=1
  IFS='|' read -ra terms <<< "$matcher"
  for term in "${terms[@]}"; do
    tool=$(codex_tool_for "$term")
    printf '%s\n' "$codex_matchers" | while read -r m; do
      printf '%s' "$tool" | grep -Eqx -- "$m" && echo hit
    done | grep -q hit || { ok=0; fail "$event $script: no Codex matcher covers $tool (Claude matcher term $term)"; }
  done
  [ "$ok" = 1 ] && pass "$event $script"
done <<< "$claude_pairs"

while IFS=$'\t' read -r event _ script; do
  [ -n "$event" ] || continue
  if [ ! -x "$script" ]; then
    fail ".codex/hooks.json points at $script, which is not an executable file"
  fi
  printf '%s\n' "$claude_pairs" | awk -F'\t' -v e="$event" -v s="$script" '$1==e && $3==s {f=1} END {exit !f}' ||
    fail "$event $script is wired for Codex but not in .claude/settings.json"
done <<< "$codex_pairs"
# A timed-out PreToolUse hook lets the call through in both clients, so
# a slow gate's budget (e2e-pre-merge.sh kills its run well inside it)
# only holds if both clients give the hook the same, explicit timeout.
timeouts='.hooks | to_entries[] | .value[] | .hooks[]
  | "\(.command | capture("(?<p>\\.claude/hooks/[^\" ]+)").p)\t\(.timeout // "default")"'
if [ "$(jq -r "$timeouts" .claude/settings.json | sort)" = "$(jq -r "$timeouts" .codex/hooks.json | sort)" ]; then
  pass "hook timeouts match across clients"
else
  fail "hook timeouts differ between .claude/settings.json and .codex/hooks.json"
fi
if jq -r "$timeouts" .claude/settings.json | grep -qx '.claude/hooks/e2e-pre-merge.sh	600'; then
  pass "e2e-pre-merge.sh has an explicit 600s timeout"
else
  fail "e2e-pre-merge.sh needs an explicit \"timeout\": 600 (its run budget is sized against it)"
fi

if jq -e '[.hooks[][].hooks[].command | test("AGENT_CLIENT=codex")] | all' .codex/hooks.json >/dev/null; then
  pass "every Codex hook runs with AGENT_CLIENT=codex"
else
  fail "every .codex/hooks.json command must set AGENT_CLIENT=codex"
fi

echo
echo "FAIL: $FAIL"
exit "$FAIL"
