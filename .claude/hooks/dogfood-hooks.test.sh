#!/usr/bin/env bash
# Test matrix for the two dogfooding hooks, go-vet-on-edit.sh and
# e2e-pre-merge.sh, under both Claude Code and Codex payloads.
#
# What differs between the clients is the input, not the work: Codex
# edits through apply_patch (paths inside the patch text, not
# .tool_input.file_path) and exports no CLAUDE_PROJECT_DIR. So the
# matrix asserts which payloads reach `go run` and in which directory,
# with a stub `go` on PATH that records its cwd and fails -- a real
# markgate run is what e2e.sh is for.
#
# Usage: bash .claude/hooks/dogfood-hooks.test.sh
# Exit code = number of failures.

set -u
HOOKS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

REPO="$SANDBOX/repo"
mkdir -p "$REPO/sub" "$SANDBOX/bin"
git -C "$REPO" init -q -b feat
cat > "$SANDBOX/bin/go" <<'STUB'
#!/bin/sh
pwd -P > "$GO_CWD_FILE"
[ -n "${GO_STUB_IGNORE_TERM:-}" ] && trap '' TERM
if [ -n "${GO_STUB_SLEEP:-}" ]; then
  # A run that outlives the hook's budget; its pid shows whether the
  # watchdog stopped it (and its process group) or left it running.
  sleep "$GO_STUB_SLEEP" &
  echo $! > "$GO_CHILD_PID_FILE"
  wait
fi
exit 1
STUB
chmod +x "$SANDBOX/bin/go"
export GO_CWD_FILE="$SANDBOX/go-cwd"
export PATH="$SANDBOX/bin:$PATH"
REPO_REAL=$(cd "$REPO" && pwd -P)

PASS=0
FAIL=0

record() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"
  else
    FAIL=$((FAIL+1)); printf '  FAIL  %s (want %s, got %s)\n' "$1" "$2" "$3"
  fi
}

# want=ran means the hook reached `go run` from the repo root (and so
# exits 2 against the failing stub); want=skip means it exited 0 first.
run_case() {
  local label="$1" hook="$2" want="$3" payload="$4" client="$5"
  local got rc
  rm -f "$GO_CWD_FILE"
  if [ "$client" = claude ]; then
    printf '%s' "$payload" | CLAUDE_PROJECT_DIR="$REPO" bash "$HOOKS/$hook" >/dev/null 2>&1
  else
    (cd / && printf '%s' "$payload" | env -u CLAUDE_PROJECT_DIR AGENT_CLIENT=codex bash "$HOOKS/$hook" >/dev/null 2>&1)
  fi
  rc=$?
  case "$rc:$(cat "$GO_CWD_FILE" 2>/dev/null)" in
    "0:") got=skip ;;
    "2:$REPO_REAL") got=ran ;;
    *) got="exit $rc, go cwd '$(cat "$GO_CWD_FILE" 2>/dev/null)'" ;;
  esac
  record "$client: $label" "$want" "$got"
}

claude_edit() { printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$REPO/$1"; }
codex_patch() {
  PATCH="$1" CWD="$REPO/sub" python3 -c 'import json,os;print(json.dumps({"tool_name":"apply_patch","turn_id":"t1","model":"m","cwd":os.environ["CWD"],"tool_input":{"command":os.environ["PATCH"]}}))'
}
bash_cmd() {
  CMD="$1" CWD="$REPO/sub" python3 -c 'import json,os;print(json.dumps({"tool_name":"Bash","turn_id":"t1","cwd":os.environ["CWD"],"tool_input":{"command":os.environ["CMD"]}}))'
}

P=$'*** Begin Patch\n'
E=$'*** End Patch'

echo "=== go-vet-on-edit.sh ==="
run_case ".go edit"     go-vet-on-edit.sh ran  "$(claude_edit internal/x.go)" claude
run_case "non-.go edit" go-vet-on-edit.sh skip "$(claude_edit README.md)"     claude
run_case "update .go"   go-vet-on-edit.sh ran  "$(codex_patch "${P}*** Update File: internal/x.go"$'\n@@\n-a\n+b\n'"$E")" codex
run_case "add .go after a non-.go file" go-vet-on-edit.sh ran \
  "$(codex_patch "${P}*** Update File: README.md"$'\n@@\n-a\n+b\n'"*** Add File: internal/y.go"$'\n+package y\n'"$E")" codex
run_case "delete .go"   go-vet-on-edit.sh ran  "$(codex_patch "${P}*** Delete File: internal/x.go"$'\n'"$E")" codex
run_case "rename to .go" go-vet-on-edit.sh ran "$(codex_patch "${P}*** Update File: notes.txt"$'\n'"*** Move to: internal/z.go"$'\n'"$E")" codex
run_case "indented header, tab after colon" go-vet-on-edit.sh ran "$(codex_patch "${P}  *** Update File:"$'\t'"internal/x.go"$'\n'"$E")" codex
run_case "non-.go patch" go-vet-on-edit.sh skip "$(codex_patch "${P}*** Update File: README.md"$'\n@@\n-a.go\n+b.go\n'"$E")" codex

echo "=== e2e-pre-merge.sh ==="
# Same class as guard-main-branch.sh (#80, #100): `gh pr merge` anywhere
# in the command, in any spelling the shell runs, reaches the gate.
# The verb is assembled so this file does not trip the hook it tests.
M="mer""ge"
NL=$'\n'
MERGES=(
  "gh pr $M 5 --squash"
  "cd sub && gh pr $M 5"
  "git push && gh pr $M 5 --squash --delete-branch"
  "true; gh pr $M"
  "gh${TAB:=$'\t'}pr${TAB}$M 5"
  "gh \\${NL}  pr $M 5"
  "gh -R o/r pr $M 5"
  "gh pr -R o/r $M 5"
  "gh pr --repo=o/r $M 5"
  "gh pr --repo 'o/r' $M 5"
  "gh -R \$(git remote get-url origin) pr $M 5"
  "gh pr --repo \$(x) $M 5"
  "gh -R \$(a \$(b \$(c))) pr $M 5"
  "gh \$sub $M 5"
  "gh pr \$verb 5"
  "gh pr 2>&1 $M 101"
  "gh api -X PUT repos/o/r/pulls/\$(gh pr view --json number -q .number)/$M"
  "\"\$SHELL\" <<'EOF'${NL}gh pr $M 101${NL}EOF"
  "command \"\$GH\" pr $M 5"
  "gh pr 2> >(cat >&2) $M 101"
  "# example\\${NL}gh pr $M 101"
  "<<'EOF' 'bash'${NL}gh pr $M 101${NL}EOF"
  "gh api graphql --input - <<'JSON'${NL}{\"query\":\"mutation { ${M}PullRequest(input:{}) { clientMutationId } }\"}${NL}JSON"
  "gh api graphql -f query=\"\$(cat <<'EOF'${NL}mutation { ${M}PullRequest(input:{}) { clientMutationId } }${NL}EOF${NL})\""
  "gh alias set land 'pr $M' && gh land 101"
  "gh api graphql -f query='mutation(\$id: ID!) {${NL}  ${M}PullRequest(input: {pullRequestId: \$id}) {${NL}    clientMutationId${NL}  }${NL}}' -f id=x"
  "cat <<EOF${NL}\$(${NL}gh pr $M 101${NL})${NL}EOF"
  "<<'EOF' bash${NL}gh pr $M 101${NL}EOF"
  "gh -R o/r pr \"\$v\" 5"
  "/opt/homebrew/bin/gh pr $M 5"
  "GH_TOKEN=x gh pr $M 5"
  "env GH_REPO=o/r gh pr $M 5"
  "\"gh\" pr \"$M\" 5"
  "bash -c 'gh pr $M 5'"
  "x=\$(gh pr $M 5)"
  "grep -q . <<< \"\$x\"${NL}gh pr $M 5"
  "echo \$((1<<2))${NL}gh pr $M 5"
  "\$GH pr $M 5"
  "gh api -X PUT repos/o/r/pulls/5/$M"
  "gh api graphql -f query='mutation { ${M}PullRequest(input: {}) { clientMutationId } }'"
)
SKIPS=(
  "gh pr view 5"
  "gh pr list --search $M"
  "cat > notes.md <<'EOF'${NL}gh pr $M 5${NL}EOF"
  "git $M main"
  "mygh pr $M 5"
)
for client in claude codex; do
  for c in "${MERGES[@]}"; do run_case "runs: ${c//$NL/\\n}" e2e-pre-merge.sh ran  "$(bash_cmd "$c")" "$client"; done
  for c in "${SKIPS[@]}";  do run_case "skips: ${c//$NL/\\n}" e2e-pre-merge.sh skip "$(bash_cmd "$c")" "$client"; done
done

echo "=== e2e-pre-merge.sh: gh aliases ==="
# A private gh config, so the user's own aliases neither help nor hurt.
mkdir -p "$SANDBOX/gh"
printf 'aliases:\n  p: pr\n  pr.land: pr %s --squash\n  v: pr view\n' "$M" > "$SANDBOX/gh/config.yml"
export GH_CONFIG_DIR="$SANDBOX/gh"
for client in claude codex; do
  run_case "alias for pr, then merge" e2e-pre-merge.sh ran  "$(bash_cmd "gh p $M 42")"  "$client"
  run_case "dotted alias for pr merge" e2e-pre-merge.sh ran "$(bash_cmd "gh pr.land 42")" "$client"
  run_case "alias for pr view"        e2e-pre-merge.sh skip "$(bash_cmd "gh v 42")"     "$client"
done
unset GH_CONFIG_DIR

echo "=== e2e-pre-merge.sh: a run past its budget refuses, never hangs ==="
# A client that times the hook out lets the merge through, so the hook
# must give up first, refuse, and leave nothing running.
export GO_CHILD_PID_FILE="$SANDBOX/go-child"
for client in claude codex; do
  rm -f "$GO_CHILD_PID_FILE"
  start=$(date +%s)
  if [ "$client" = claude ]; then
    bash_cmd "gh pr $M 5" | GO_STUB_SLEEP=60 MARKGATE_E2E_BUDGET_SEC=2 CLAUDE_PROJECT_DIR="$REPO" \
      bash "$HOOKS/e2e-pre-merge.sh" >/dev/null 2>&1
  else
    (cd / && bash_cmd "gh pr $M 5" | GO_STUB_SLEEP=60 MARKGATE_E2E_BUDGET_SEC=2 \
      env -u CLAUDE_PROJECT_DIR AGENT_CLIENT=codex bash "$HOOKS/e2e-pre-merge.sh" >/dev/null 2>&1)
  fi
  rc=$?
  took=$(( $(date +%s) - start ))
  child=$(cat "$GO_CHILD_PID_FILE" 2>/dev/null)
  alive=no
  [ -n "$child" ] && kill -0 "$child" 2>/dev/null && { alive=yes; kill "$child"; }
  record "$client: over budget -> exit 2 within 10s, run stopped" "2 fast no" \
    "$rc $([ "$took" -le 10 ] && echo fast || echo "slow(${took}s)") $alive"
done

# A run that ignores TERM must still be stopped inside the budget's grace.
rm -f "$GO_CHILD_PID_FILE"
start=$(date +%s)
bash_cmd "gh pr $M 5" | GO_STUB_IGNORE_TERM=1 GO_STUB_SLEEP=60 MARKGATE_E2E_BUDGET_SEC=2 CLAUDE_PROJECT_DIR="$REPO" \
  bash "$HOOKS/e2e-pre-merge.sh" >/dev/null 2>&1
rc=$?
took=$(( $(date +%s) - start ))
child=$(cat "$GO_CHILD_PID_FILE" 2>/dev/null)
alive=no
[ -n "$child" ] && kill -0 "$child" 2>/dev/null && { alive=yes; kill -KILL "$child"; }
record "TERM-ignoring run: exit 2 within 10s, run killed" "2 fast no" \
  "$rc $([ "$took" -le 10 ] && echo fast || echo "slow(${took}s)") $alive"

# A run that exits 0 on TERM after the budget is still a refusal: the
# budget was spent, the suite did not pass in it.
cat > "$SANDBOX/bin/go-term0" <<'STUB'
#!/bin/sh
trap 'exit 0' TERM
sleep 30 &
wait
STUB
chmod +x "$SANDBOX/bin/go-term0"
mkdir -p "$SANDBOX/bin2"; ln -sf "$SANDBOX/bin/go-term0" "$SANDBOX/bin2/go"
start=$(date +%s)
bash_cmd "gh pr $M 5" | PATH="$SANDBOX/bin2:$PATH" MARKGATE_E2E_BUDGET_SEC=1 CLAUDE_PROJECT_DIR="$REPO" \
  bash "$HOOKS/e2e-pre-merge.sh" >/dev/null 2>&1
rc=$?
took=$(( $(date +%s) - start ))
record "run exits 0 on TERM after the budget: still exit 2, fast" "2 fast" \
  "$rc $([ "$took" -le 10 ] && echo fast || echo "slow(${took}s)")"

# A client that cancels the hook must not leave the run behind, since it
# sits in its own process group.
rm -f "$GO_CHILD_PID_FILE"
for ignore in "" 1; do
  rm -f "$GO_CHILD_PID_FILE"
  bash_cmd "gh pr $M 5" | GO_STUB_IGNORE_TERM=$ignore GO_STUB_SLEEP=60 CLAUDE_PROJECT_DIR="$REPO" \
    bash "$HOOKS/e2e-pre-merge.sh" >/dev/null 2>&1 &
  hook=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$GO_CHILD_PID_FILE" ] && break; sleep 0.5; done
  kill -TERM "$hook" 2>/dev/null
  wait "$hook" 2>/dev/null
  sleep 4
  child=$(cat "$GO_CHILD_PID_FILE" 2>/dev/null)
  alive=no
  [ -n "$child" ] && kill -0 "$child" 2>/dev/null && { alive=yes; kill -KILL "$child"; }
  record "cancelled hook stops its run${ignore:+ (run ignores TERM)}" "started no" \
    "$([ -n "$child" ] && echo started || echo never-started) $alive"
done

echo
echo "PASS: $PASS"
echo "FAIL: $FAIL"
exit "$FAIL"
