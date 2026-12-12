#!/usr/bin/env bash
# Test matrix for guard-main-branch.sh.
#
# The hook has failed in both directions: it missed `git add -A && git
# commit` (a prefix-only match, #80), it blocked writing a file that
# merely contained a git command (a heredoc body, #81), and it missed
# tabs, spaced option values and `<<` that was not a heredoc (#99). Both
# directions are silent -- a miss lets a commit onto main, a false
# positive trains the reader to route around the guard -- so the matrix
# asserts BOTH directions, and asserts them per CLASS of input (every
# separator, wrapper, quoting and heredoc shape crossed with the verbs)
# rather than per input that last went wrong.
#
# Usage: bash .claude/hooks/guard-main-branch.test.sh
# Exit code = number of failures.

set -u
HOOK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/guard-main-branch.sh"
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

REPO="$SANDBOX/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email t@e
git -C "$REPO" config user.name T
: > "$REPO/seed"
git -C "$REPO" add -A
git -C "$REPO" -c commit.gpgsign=false commit -qm init
git -C "$REPO" branch -q feat
mkdir -p "$REPO/sub"

PASS=0
FAIL=0

# The verbs are assembled rather than written, so this file does not
# trip the very hook it tests when an agent writes it from main.
V="com""mit"
VERBS=("com""mit" "pu""sh" "mer""ge" "re""base" "cherry""-pick" "re""vert" "a""m")

# want=2 means "must refuse", want=0 means "must allow".
# Every case runs twice, once per client. Claude Code exports
# CLAUDE_PROJECT_DIR; Codex does not, and sends turn_id plus the session's
# cwd instead. The Codex run starts from / with cwd pointing into a
# subdirectory, so a hook that read the branch of its own process cwd
# instead of the session's repo would allow every case and fail the
# refusals below.
check() {
  local label="$1" want="$2" cmd="$3"
  local got
  jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' |
    CLAUDE_PROJECT_DIR="$REPO" bash "$HOOK" >/dev/null 2>&1
  got=$?
  record "claude: $label" "$want" "$got"

  (cd / && jq -nc --arg c "$cmd" --arg d "$REPO/sub" \
      '{tool_name:"Bash",turn_id:"t1",model:"m",cwd:$d,tool_input:{command:$c}}' |
    env -u CLAUDE_PROJECT_DIR AGENT_CLIENT=codex bash "$HOOK" >/dev/null 2>&1)
  got=$?
  record "codex:  $label" "$want" "$got"
}

record() {
  local label="$1" want="$2" got="$3"
  if [ "$got" = "$want" ]; then
    PASS=$((PASS+1)); [ -n "${VERBOSE:-}" ] && printf '  PASS  %s\n' "$label"
  else
    FAIL=$((FAIL+1)); printf '  FAIL  %s (want exit %s, got %s)\n' "$label" "$want" "$got"
  fi
  return 0
}

# Templates: GIT is replaced by the git invocation, VERB by a verb.
# Each refusal template is run with every verb, so a shape that only
# works for one verb cannot hide.
expand() { local t="$1" g="$2" v="$3"; t=${t//GIT/$g}; printf '%s' "${t//VERB/$v}"; }

NL=$'\n'
TAB=$'\t'

# How git is spelled and reached. Each is "<label>|<text>".
GIT_FORMS=(
  "plain|git"
  "tab separator|git${TAB}"
  "many blanks|git ${TAB}  "
  "continuation|git \\${NL}  "
  "-C dir|git -C /repo"
  "-Cdir attached|git -C/repo"
  "-C quoted value with space|git -C \"my dir\""
  "-C escaped space|git -C my\\ dir"
  "--git-dir spaced value (#99)|git --git-dir .git"
  "--git-dir=value|git --git-dir=.git"
  "--work-tree spaced|git --work-tree 'a b'"
  "--namespace spaced|git --namespace ns"
  "--config-env spaced|git --config-env core.x=Y"
  "-c k=v|git -c user.name=x"
  "-c quoted k=v w|git -c \"user.name=a b\""
  "redirect before the verb|git 2>&1"
  "redirect to a substitution|git 2>\"\$(printf /dev/null)\""
  "redirect to a process substitution|git 2> >(cat >&2)"
  "-C \$( ) spanning lines|git -C \"\$(${NL}  git rev-parse --show-toplevel${NL})\""
  "-C three-deep \$( ) with a pipe|git -C \$(echo \$(echo \$(pwd)) | cat)"
  "redirect to a file before the verb|git -C x 2>/dev/null"
  "-C \$( ) value|git -C \$(git rev-parse --show-toplevel)"
  "-C \$( )/x value|git -C \$(pwd)/x"
  "-c k=\$( ) value|git -c user.name=\$(whoami)"
  "-c k=\$(( )) value|git -c x=\$((1+1))"
  "-C nested \$( \$( ) )|git -C \$(dirname \$(dirname \$(pwd)))"
  "-C backtick value|git -C \`pwd\`"
  "--work-tree <( )|git --work-tree <(true)"
  "boolean flags|git --no-pager -P --literal-pathspecs"
  "mixed run|git -c a.b=c --git-dir .git -C x --no-pager"
  "absolute path|/usr/bin/git"
  "relative path|./bin/git"
  "upper case|GIT"
  "quoted program|\"git\""
  "split quoting|g'i't"
  "backslash|\\git"
  "env prefix|FOO=1 BAR='x y' git"
  "env wrapper|env FOO=1 git"
  "command wrapper|command git"
  "exec wrapper|exec git"
  "time wrapper|time git"
  "xargs|xargs git"
)
# Where the invocation sits in the command.
CONTEXTS=(
  "alone|GIT VERB -m x"
  "after &&|git add -A && GIT VERB"
  "after ;|true; GIT VERB"
  "after ||||false || GIT VERB"
  "in a pipe|echo y | GIT VERB"
  "next line|git status${NL}GIT VERB"
  "subshell|(GIT VERB)"
  "group|{ GIT VERB; }"
  "negated|! GIT VERB"
  "if condition|if GIT VERB; then :; fi"
  "then branch|if true; then GIT VERB; fi"
  "for body|for f in a; do GIT VERB; done"
  "while condition|while GIT VERB; do break; done"
  "case branch|case a in a) GIT VERB;; esac"
  "coproc|coproc GIT VERB"
  "command substitution|x=\$(GIT VERB)"
  "backticks|x=\`GIT VERB\`"
  "bash -c|bash -c \"GIT VERB -m x\""
  "sh -c single quotes|sh -c 'GIT VERB'"
  "eval|eval \"GIT VERB\""
  "after a here-string (#99)|grep -q . <<< \"\$x\"${NL}GIT VERB -am wip"
  "after a here-string, same line|grep -q . <<<x && GIT VERB"
  "after << in double quotes (#99)|echo \"<<X\"${NL}GIT VERB"
  "after << in single quotes|echo '<<X'${NL}GIT VERB"
  "after << in arithmetic (#99)|echo \$((1<<n))${NL}GIT VERB"
  "after << in (( ))|((x<<=1))${NL}GIT VERB"
  "after << in a comment|true # see <<X${NL}GIT VERB"
  "after a closed heredoc|cat > f <<'EOF'${NL}hi${NL}EOF${NL}GIT VERB"
  "on the heredoc opener line|GIT VERB -F - <<'EOF'${NL}msg${NL}EOF"
  "after the opener on its line|cat > f <<EOF && GIT VERB${NL}hi${NL}EOF"
  "unterminated heredoc|cat > f <<EOF${NL}hi${NL}GIT VERB"
  "heredoc fed to bash|bash <<'EOF'${NL}GIT VERB${NL}EOF"
  "heredoc piped to sh|cat <<'EOF' | sh${NL}GIT VERB${NL}EOF"
  "heredoc written then run|cat > /tmp/x.sh <<'EOF'${NL}GIT VERB${NL}EOF${NL}bash /tmp/x.sh"
  "heredoc written then ./run|cat > x.sh <<'EOF'${NL}GIT VERB${NL}EOF${NL}chmod +x x.sh && ./x.sh"
  "heredoc written then make|cat > Makefile <<'EOF'${NL}x:${NL}${TAB}GIT VERB${NL}EOF${NL}make x"
  "heredoc written then npm run|cat > package.json <<'EOF'${NL}{\"scripts\":{\"x\":\"GIT VERB\"}}${NL}EOF${NL}npm run x"
  "\$( ) in an unquoted heredoc body|cat > f <<EOF${NL}\$(GIT VERB)${NL}EOF"
  "backticks in an unquoted heredoc body|cat > f <<EOF${NL}\`GIT VERB\`${NL}EOF"
  "heredoc fed to a quoted shell name|\"bash\" <<'EOF'${NL}GIT VERB${NL}EOF"
  "heredoc fed to b'a'sh|b'a'sh <<'EOF'${NL}GIT VERB${NL}EOF"
  "heredoc run in a for loop|cat > x.sh <<'EOF'${NL}GIT VERB${NL}EOF${NL}for f in x.sh; do bash \"\$f\"; done"
  "heredoc run in an if|cat > x <<EOF${NL}GIT VERB${NL}EOF${NL}if bash x; then :; fi"
  "multi-line \$( ) in an unquoted body|cat > f <<EOF${NL}\$(${NL}GIT VERB -m x${NL})${NL}EOF"
  "multi-line backticks in an unquoted body|cat > f <<EOF${NL}\`${NL}GIT VERB${NL}\`${NL}EOF"
  "heredoc to \"\$SHELL\"|\"\$SHELL\" <<'EOF'${NL}GIT VERB${NL}EOF"
  "a delimiter with a trailing blank does not close|cat <<EOF${NL}EOF ${NL}: <<X${NL}EOF${NL}GIT VERB${NL}X"
  "bash -c with inner quoting|bash -c 'GIT -c \"user.name=A B\" \"VERB\" -m x'"
  "comment ending in a backslash|# example\\${NL}GIT VERB"
  "heredoc before a quoted shell name|<<'EOF' 'bash'${NL}GIT VERB${NL}EOF"
  "quoted env value before the shell|FOO='a b' bash <<'EOF'${NL}GIT VERB${NL}EOF"
  "heredoc before the shell name|<<'EOF' bash${NL}GIT VERB${NL}EOF"
  "continuation inside a body run by bash|bash <<'EOF'${NL}git \\${NL}VERB -m x${NL}EOF"
  "heredoc to python|python3 <<'EOF'${NL}import os; os.system('GIT VERB')${NL}EOF"
  "heredoc inside \$( ) piped to sh|echo \"\$(cat <<'EOF'${NL}GIT VERB${NL}EOF${NL})\" | sh"
)

git -C "$REPO" checkout -q main
echo "=== on main: every spelling, context and verb must be refused ==="
# Every spelling in a few contexts that change how the line is cut up
# (rotating the verb), then every context with every verb. The full
# spelling x context product adds ~70s and found nothing these miss.
FORM_CONTEXTS=("alone|GIT VERB -m x" "after &&|git add -A && GIT VERB"
  "inside bash -c|bash -c \"GIT VERB\"" "after a here-string|grep -q . <<< \"\$x\"${NL}GIT VERB")
i=0
for ctx in "${FORM_CONTEXTS[@]}"; do
  for form in "${GIT_FORMS[@]}"; do
    v=${VERBS[$((i % ${#VERBS[@]}))]}; i=$((i+1))
    check "${ctx%%|*} / ${form%%|*} / $v" 2 "$(expand "${ctx#*|}" "${form#*|}" "$v")"
  done
done
for v in "${VERBS[@]}"; do
  for ctx in "${CONTEXTS[@]}"; do
    check "${ctx%%|*} / $v" 2 "$(expand "${ctx#*|}" git "$v")"
  done
done

echo "=== on main: the verb or the program only known at run time must be refused ==="
check "git \$V"                  2 "V=$V; git \$V -m x"
check "git \"\$V\""              2 "git \"\$V\" -m x"
check "git \${V}"                2 "git \${V}"
check "git \$(echo verb)"        2 "git \$(echo $V)"
check "brace expansion"          2 "git {$V,}"
check "glob"                     2 "git c?mmit"
check "\$GIT verb"               2 "GIT=git; \$GIT $V"
check "quoted value, then a quoted verb"  2 "git -c 'user.name=A B' \"$V\" -m x"
check "quoted value, then a split verb"   2 "git -c 'user.name=A B' c'om'mit -m x"
check "quoted -C value, then quoted push" 2 "git -C \"my dir\" 'push'"
check "alias defined in the same command" 2 "git config alias.ship push && git ship"
check "if \$GIT verb"            2 "if \$GIT $V; then :; fi"
check "command \"\$GIT\" verb at line start" 2 "command \"\$GIT\" $V"
check "exec \"\$GIT\" verb at line start"    2 "exec \"\$GIT\" $V"
check "env \"\$GIT\" verb at line start"     2 "env \"\$GIT\" $V"
check "-C value with a quoted paren in \$( )" 2 "git -C \$(pwd | cut -d'(' -f1) $V -m x"
check "do \"\$G\" verb"           2 "for f in a; do \"\$G\" $V; done"
check "\"\$(command -v git)\" verb" 2 "\"\$(command -v git)\" $V -m x"
check "ANSI-C quoted program"    2 "\$'git' $V"
check "ANSI-C escaped program"   2 "\$'\\x67it' $V"
check "inline alias -c"          2 "git -c alias.c=$V c -m x"
check "inline alias --config-env" 2 "git --config-env alias.c=X c"
check "inline alias env"         2 "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.c GIT_CONFIG_VALUE_0=$V git c"
git -C "$REPO" config alias.ci "$V -v"
git -C "$REPO" config alias.sh '!echo'
git -C "$REPO" config alias.st status
git -C "$REPO" config alias.c2 ci
git -C "$REPO" config alias.wip "-c commit.gpgsign=false $V"
check "repo alias for a verb"    2 "git ci -m x"
check "repo alias, compound"     2 "git add -A && git -C /repo ci"
check "repo shell alias (!)"     2 "git sh"
check "alias of an alias"        2 "git c2"
git -C "$REPO" config alias.snap CI
check "alias chain through an upper-case name" 2 "git snap"
git -C "$REPO" config alias.foo.bar "$V"
check "dotted alias name"        2 "git foo.bar -m x"
check "alias starting with an option" 2 "git wip"
for n in 1 2 3 4 5 6 7 8 9 10 11; do git -C "$REPO" config "alias.l$n" "l$((n+1))"; done
git -C "$REPO" config alias.l12 "$V"
check "alias chain 12 deep"      2 "git l1"
git -C "$REPO" config alias.qv "-c 'user.name=a b' $V"
check "alias with a quoted multi-word option value" 2 "git qv"

echo "=== on main: non-writes must be allowed ==="
check "repo alias for a read"    0 "git st"
git -C "$REPO" config alias.lg "log --format='%h %s'"
check "quoted alias for a read"  0 "git lg"
git -C "$REPO" config alias.example "co\"mm\"it"
check "alias with quotes inside the verb" 2 "git example -m x"
git -C "$REPO" config --unset alias.example
check "-C \$( ) read with a verb as --grep" 0 "git -C \$(pwd) log --grep merge"
check "git 2>&1 status"          0 "git 2>&1 status"
check "-C \$(a \$(b)/x) log --grep" 0 "git -C \$(dirname \$(pwd)/internal) log --grep push"
check "-C backticks log --grep"  0 "git -C \`pwd\` log --oneline --grep merge"
check "a comment, then a read"   0 "git status # then push"
check "--git-dir=\$var for a read" 0 "git --git-dir=\"\$dir\" status"
check "--git-dir \$var for a read" 0 "git --git-dir \$dir log -1"
check "-C \$var for a read"      0 "git -C \"\$d\" status"
check "--work-tree=\$( ) for a read" 0 "git --work-tree=\$(pwd) diff"
check "quoted heredoc body with \$( ) text" 0 "cat > f <<'EOF'${NL}\$(git $V)${NL}EOF"
check "writing a script that contains one (the #81 false positive)" 0 \
  "$(printf 'cat > e2e.sh <<%sEOF%s\nnew_repo() {\n  git init -q\n  git add . && git %s -qm init\n}\nEOF' "'" "'" "$V")"
for v in "${VERBS[@]}"; do
  check "heredoc body, quoted delimiter / $v"   0 "cat > f <<'EOF'${NL}git $v -m x${NL}EOF"
  check "heredoc body, double-quoted / $v"      0 "cat > f <<\"SH\"${NL}git $v${NL}SH"
  check "heredoc body, bare / $v"               0 "cat > f <<SH${NL}git $v${NL}SH"
  check "heredoc body, backslash delim / $v"    0 "cat > f <<\\SH${NL}git $v${NL}SH"
  check "heredoc body, <<- form / $v"           0 "cat > f <<-SH${NL}${TAB}git $v${NL}${TAB}SH"
  check "heredoc body, tee / $v"                0 "mkdir -p d && tee d/f >/dev/null <<'EOF'${NL}git $v${NL}EOF"
  check "PR body in \$(cat <<EOF) / $v"         0 "gh pr create --title t --body \"\$(cat <<'EOF'${NL}Run git $v first.${NL}EOF${NL})\""
  check "heredoc after <<< on the same line / $v" 0 "grep -q . <<< \"\$x\" && cat > f <<'EOF'${NL}git $v${NL}EOF"
done
for t in "Open source docs" "tests expect a clean tree" "bash completion" "node script"; do
  check "issue title \"$t\" with a heredoc body" 0 \
    "gh issue create --title \"$t\" --body-file - <<'EOF'${NL}steps: git $V -m x${NL}EOF"
done
check "trailing backslash in a quoted body, then a real run (bash does not join there)" 2 \
  "cat > a.sh <<'EOF'${NL}echo a \\${NL}EOF${NL}git $V -m x${NL}cat > b <<'EOF'${NL}y${NL}EOF"
check "trailing backslash in a quoted body, nothing else" 0 \
  "cat > a.sh <<'EOF'${NL}echo a \\${NL}git $V${NL}EOF"
check "heredoc doc, then git status"     0 "cat > a.md <<'EOF'${NL}git $V${NL}EOF${NL}git status"
check "git status, then heredoc doc"     0 "git status && cat > a.md <<'EOF'${NL}git push${NL}EOF"
check "heredoc doc, then sed -n / find"  0 "cat > a.md <<'EOF'${NL}git $V${NL}EOF${NL}sed -n 1p a.md; find . -name a.md"
check "-C \$( ) read piped into grep"   0 "git -C \$(pwd) log --oneline | grep merge"
check "-C nested \$( ) read piped into grep" 0 "git -C \$(dirname \$(dirname \$(pwd))) log | grep merge"
check "\$GIT read piped into grep"      0 "\$GIT log --oneline | grep merge"
check "two heredocs in one command"      0 "$(printf 'cat > a <<%sA%s\ngit %s x\nA\ncat > b <<%sB%s\ngit push\nB' "'" "'" "$V" "'" "'")"
check "two heredocs on one line"         0 "cat <<A > a; cat <<B > b${NL}git $V${NL}A${NL}git push${NL}B"
check "here-string alone"                0 "grep -q . <<< \"\$x\""
check "arithmetic shift alone"           0 "echo \$((1<<4))"
check "git merge-tree (read-only)"       0 "git merge-tree a b"
check "git commit-graph (read-only)"     0 "git $V-graph verify"
check "git log --grep"                   0 "git log --grep $V"
check "git --no-pager log --grep"        0 "git --no-pager log --grep $V"
check "git -C dir log"                   0 "git -C \"my dir\" log -1"
check "git log with an expansion arg"    0 "git log \"\$range\""
check "git status, tab separated"        0 "git${TAB}status"
check "not git at all"                   0 "mygit $V; git-foo $V; echo done"
check "a verb in plain text"             0 "echo 'run the tests before you push'"

echo "=== on a feature branch: everything allowed ==="
git -C "$REPO" checkout -q feat
for ctx in "${CONTEXTS[@]}"; do
  check "${ctx%%|*}" 0 "$(expand "${ctx#*|}" git "$V")"
done
check "repo alias"      0 "git ci -m x"
check "\$GIT verb"      0 "\$GIT $V"

echo
echo "PASS: $PASS"
echo "FAIL: $FAIL"
exit "$FAIL"
