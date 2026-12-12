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
for client in claude codex; do
  run_case "gh pr merge" e2e-pre-merge.sh ran  "$(bash_cmd 'gh pr merge 5 --squash')" "$client"
  run_case "gh pr view"  e2e-pre-merge.sh skip "$(bash_cmd 'gh pr view 5')"          "$client"
done

echo
echo "PASS: $PASS"
echo "FAIL: $FAIL"
exit "$FAIL"
