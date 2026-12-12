#!/bin/bash
# PreToolUse hook: refuse mutating git commands on main.
#
# After a PR merges, local state can drift — the remote deleted the
# feature branch, but the old branch is still checked out, or a
# checkout to main slipped in unnoticed. Claude then commits to main
# locally. The project's branch-protection rule rejects the push, so
# the commit has to be unwound (cherry-pick to a new branch, reset
# main). This hook catches the mistake at commit time.
#
# Blocks `git commit` / `push` / `merge` / `rebase` / `cherry-pick` /
# `revert` / `am` (and git aliases for them) when the current branch is
# `main`. Exits 2 so the client surfaces it as a blocking error and the
# agent sees the diagnostic. Exits 0 silently on non-git or off-main
# commands.
#
# Input (stdin): the tool-use JSON from Claude Code or Codex; we need
# .tool_input.command.

set -u
input=$(cat)
command=$(printf '%s' "$input" | jq -r '.tool_input.command // empty')

# Matched anywhere in the command, not only at the start: these arrive
# inside a compound far more often than alone
# (`git add -A && git commit ...`), and a prefix-only match let exactly
# that through once (#80). The global-option run covers `git -C <dir>
# commit`, `git --git-dir .git commit` and `git -c k=v commit`, which is
# how the mistake reaches a repo the shell is not sitting in. Requiring a
# word end after the verb keeps read-only lookalikes out (`git
# merge-tree`), and anchoring the left side keeps `mygit commit` and
# `git log --grep commit` out.
#
# The text is normalized first (lib/command-scan.sh: continuations,
# heredoc bodies, quote removal); that file says why each step is safe.
# Quoted strings are NOT excised: `bash -c "git commit"` is a real
# commit. A heredoc body is excised because the shell never executes
# it -- and kept whenever something in the command might.
# shellcheck source=lib/command-scan.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/command-scan.sh"

views=$(printf '%s' "$command" | cmd_views)

# A command that mentions neither git nor an expansion in command
# position cannot reach a git write: skip the branch and config lookups.
if ! printf '%s' "$views" | cmd_match "git|${CS_DYN_PROG}"; then
  exit 0
fi

# Claude Code exports CLAUDE_PROJECT_DIR; Codex does not, so fall back to
# the repo holding the session's cwd (both clients send .cwd).
project_dir=${CLAUDE_PROJECT_DIR:-}
if [ -z "$project_dir" ]; then
  cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
  project_dir=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null || echo .)
fi
cd "$project_dir" || exit 0

branch=$(git branch --show-current 2>/dev/null || echo "")
[ "$branch" = "main" ] || exit 0

# The verbs that create commits on, or move, the current branch.
verbs='commit|push|merge|rebase|cherry-pick|revert|am'
# A git alias for one of them -- or for a shell command (`!...`), which
# could be anything -- is the same verb under another name. The
# expansion is followed through leading options (`-c k=v commit`) and
# through other aliases, a few levels deep. Names compare case-
# insensitively, as git does; a dotted name (`alias.a.b`) is escaped
# for the ERE.
aliases=$(git config --get-regexp '^alias\.' 2>/dev/null | awk -v v="^(${verbs})$" '
  { name = tolower(substr($1, 7)); $1 = ""; sub(/^[ \t]+/, ""); ex[name] = $0; names[++n] = name }
  function target(e,    w, k, m) {
    m = split(e, w, /[ \t]+/)
    for (k = 1; k <= m; k++) {
      if (w[k] == "") continue
      if (w[k] ~ /^-[cC]$/ || w[k] ~ /^--(git-dir|work-tree|namespace|config-env|super-prefix|attr-source)$/) { k++; continue }
      if (w[k] ~ /^-/) continue
      return w[k]
    }
    return ""
  }
  END {
    for (i = 1; i <= n; i++) {
      e = ex[names[i]]; hit = 0
      # Past 10 levels (or a cycle, which git rejects anyway) the
      # alias counts as a verb rather than as unknown.
      for (depth = 0; depth <= 10; depth++) {
        if (depth == 10) { hit = 1; break }
        if (e ~ /^[ \t]*!/) { hit = 1; break }
        # Quoted words cannot be split here like git splits them; count
        # the alias if any word in it is a verb or another alias.
        if (e ~ /["\047\\]/) {
          q = e; gsub(/["\047\\]/, "", q); m = split(q, qw, /[ \t]+/)
          for (k = 1; k <= m; k++) if (qw[k] ~ v || (tolower(qw[k]) in ex && tolower(qw[k]) != names[i])) hit = 1
          if (hit) break
        }
        t = target(e)
        if (t ~ v) { hit = 1; break }
        t = tolower(t)
        if (!(t in ex)) break
        e = ex[t]
      }
      if (hit && names[i] ~ /^[A-Za-z0-9._-]+$/) { nm = names[i]; gsub(/\./, "\\.", nm); printf "|%s", nm }
    }
  }')
verbs="${verbs}${aliases}"

S=$CS_S
X=$CS_X
git_prog="${CS_B}${CS_P_PREFIX}git"
# Global options: the value-taking ones (git matches these names exactly,
# no abbreviations; the value may be attached or separate), then any
# boolean flag.
git_opts="(${S}+(-[cC]${S}*${X}|--(git-dir|work-tree|namespace|config-env|super-prefix|attr-source)(=${X}|${S}+${X})|-[pPvh]|--(exec-path|list-cmds)(=${X})?|--(no-pager|paginate|bare|no-replace-objects|no-lazy-fetch|literal-pathspecs|glob-pathspecs|noglob-pathspecs|icase-pathspecs|no-optional-locks|no-advice|html-path|man-path|info-path|version|help)))*"
deny=(
  # git [opts] <verb>
  "${git_prog}${git_opts}${S}+(${verbs})${CS_END}"
  # git [opts] <subcommand only known at run time>: `git $V`, `git {commit,}`
  "${git_prog}${git_opts}${S}+([^-[:space:];&|()<>][^[:space:];&|()<>]*)?[\$\`{*?[]"
  # an option value holding substitutions too deep to take apart, then
  # a verb anywhere after it: `git -C $(a $(b $(c | d))) commit`
  "${git_prog}${git_opts}${CS_OPAQUE_OPT}.*${CS_B}(${verbs})${CS_END}"
  # an alias defined inline for this one call
  "${git_prog}${git_opts}${S}+(-c${S}*|--config-env(=|${S}+))[\"']?alias\."
  "GIT_CONFIG_(PARAMETERS|KEY_[0-9]+)=.*alias\."
  # an alias for a verb defined in this same command: `git config
  # alias.ship push && git ship` (the lookup above ran before it exists)
  "${git_prog}${git_opts}${S}+config${CS_END}[^;&|]*alias\.[A-Za-z0-9-]+[=[:space:]_]+[\"']?(!|-|(${verbs})${CS_END})"
  # a program that is itself an expansion (`$GIT commit`), then a verb
  "${CS_DYN_PROG}[^;&|]*${CS_B}(${verbs})${CS_END}"
)
for re in "${deny[@]}"; do
  if printf '%s' "$views" | cmd_match "$re"; then
    printf '[markgate hook] Refusing `%s` on main.\n' "$command" >&2
    printf 'Create or switch to a feature branch first (e.g. git checkout -b docs/short-name).\n' >&2
    exit 2
  fi
done

exit 0
