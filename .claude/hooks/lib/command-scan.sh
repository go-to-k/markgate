# Shared by the PreToolUse hooks that gate a shell command by what it
# runs (guard-main-branch.sh, e2e-pre-merge.sh). Sourced, not executed.
#
# The hooks do not parse shell; they pattern-match the command text.
# That is only safe if every way of reaching the same pattern is either
# normalized away here or refused, so this file owns the whole
# mechanism and the hooks only supply patterns:
#
#   cmd_views   turns the raw command into the text the patterns run on
#   cmd_match   runs one ERE against it, case-insensitively
#
# Direction of every ambiguity: towards a match (fail closed). A false
# positive costs one rephrased command; a miss puts a commit on main.
#
# What cmd_views does, and why:
#
# 1. Joins backslash-newline continuations, so `git \<NL> commit` is
#    one line again (grep is line-oriented; the shell is not).
# 2. Removes heredoc BODIES -- data the outer shell never executes, so
#    writing a script that merely contains `git commit` (#81) is not
#    mistaken for running one. The opener is found by a quote-, `$(`-,
#    backtick- and arithmetic-aware scan, so `<<<` here-strings,
#    `"<<X"`, `'<<X'` and `$((1<<n))` are not openers (#99). Bodies are
#    kept (analyzed) when:
#      - any heredoc never meets its closing delimiter line, or
#      - the command, outside the bodies, invokes anything that could
#        execute a body or a file written from one (a shell, eval,
#        source, an interpreter, a path in command position, ...).
#        `bash <<EOF` and `cat > x <<EOF ...; ./x` are both real runs.
# 3. Emits every surviving line as written, with all quote and
#    backslash characters deleted, and as shell words (blanks inside
#    quotes turned into `_`), each also with redirections removed
#    (`git 2>&1 commit`). The quote-free copy is what the
#    shell's quote removal produces for `g"it" 'commit'`, `\git`,
#    `git "commit"`; the first keeps quoted option values with spaces
#    (`git -C "my dir" commit`) intact.
#
# Out of reach by design (documented in AGENTS.md): commands assembled
# at run time (eval of decoded text, a script file on disk), shell
# aliases/functions from the user's profile, and git config read from a
# file named by an environment variable.

# A redirection with its target (a plain, quoted or substituted word).
CS_REDIR='[0-9]*(&>>?|[<>]+&?)[[:space:]]*([^[:space:];&|()<>"'"'"'`]|"[^"]*"|'"'"'[^'"'"']*'"'"'|[$<>][(]([^()]|[(][^()]*[)])*[)])*'
# awk functions shared by the passes below (REDIR comes in via -v).
CS_AWK_FUNCS='    # Shell words: blanks inside quotes become `_`, then quotes and
    # backslashes go, so `FOO='"'"'a b'"'"' bash` reads `FOO=a_b bash`.
    function words(l,    out, q, i, c) {
      out = ""; q = ""
      for (i = 1; i <= length(l); i++) {
        c = substr(l, i, 1)
        if (q == "" && c == "\\") { out = out (substr(l, i + 1, 1) ~ /[ \t]/ ? "_" : substr(l, i + 1, 1)); i++; continue }
        if (q == "" && (c == "\047" || c == "\"")) { q = c; continue }
        if (q != "" && c == q) { q = ""; continue }
        if (q != "" && (c == " " || c == "\t")) { out = out "_"; continue }
        out = out c
      }
      return out
    }
    # Redirections removed, target included (a quoted word or a
    # substitution too): `git 2>"$(x)" push`, `<<EOF bash`.
    function unredir(l) { gsub(REDIR, " ", l); return l }
'

cmd_views() {
  local text
  text=$(awk -v REDIR="$CS_REDIR" "$CS_AWK_FUNCS"'
    function push(k) { st[++sp] = k; ad[sp] = 0 }
    function pop() { if (sp > 0) sp-- }
    function isblank(ch) { return ch == " " || ch == "\t" }
    function ismeta(ch) { return ch == ";" || ch == "&" || ch == "|" || ch == "(" || ch == ")" || ch == "<" || ch == ">" }
    # True if the line can execute a heredoc body or a file written from
    # one. In command position only, so a PR or issue title that says
    # "bash" or "script" does not count. Wrappers (env, xargs, sudo, ...)
    # run whatever follows them, so they count too.
    function keep_line(l) {
      if (l ~ /(^|[;&|()`{!]|(^|[^[:alnum:]_.-])(if|then|else|elif|do|while|until|time|coproc)[[:space:]])[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*(sh|bash|zsh|dash|ksh|mksh|fish|csh|tcsh|eval|source|exec|command|builtin|env|time|nice|nohup|timeout|xargs|parallel|watch|ssh|python[0-9.]*|node|deno|bun|npm|npx|pnpm|yarn|perl|ruby|php|make|gmake|just|task|go|cargo|rake|gradle|mvn|osascript|expect|script|su|sudo|doas|docker|podman|kubectl)([^[:alnum:]_.-]|$)/) return 1
      if (l ~ /(^|[;&|()`{!]|(^|[^[:alnum:]_.-])(if|then|else|elif|do|while|until|time|coproc)[[:space:]])[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*[^[:space:];&|()<>]*\//) return 1
      if (l ~ /(^|[;&|()`{!]|(^|[^[:alnum:]_.-])(if|then|else|elif|do|while|until|time|coproc)[[:space:]])[[:space:]]*\.[[:space:]]/) return 1
      # a program only known at run time (`"$SHELL" <<EOF`) may be a shell
      if (l ~ /(^|[;&|()`{!]|(^|[^[:alnum:]_.-])(if|then|else|elif|do|while|until|time|coproc)[[:space:]])[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*["\047]?[$`]/) return 1
      return 0
    }
    # Scans one non-body line, carrying quote / substitution state across
    # lines, and queues the delimiter of every heredoc opener on it.
    function scan(line,    i, n, c, two, three, j, d, q, prev) {
      n = length(line)
      i = 1
      while (i <= n) {
        c = substr(line, i, 1); two = substr(line, i, 2); three = substr(line, i, 3)
        k = (sp > 0) ? st[sp] : "top"
        if (k == "sq") { if (c == "\047") pop(); i++; continue }
        if (k == "arith") {
          if (c == "(") ad[sp]++
          else if (c == ")") { ad[sp]--; if (ad[sp] <= 0) pop() }
          i++; continue
        }
        if (k == "dq") {
          if (c == "\\") { i += 2; continue }
          if (c == "\"") { pop(); i++; continue }
          if (three == "$((") { push("arith"); ad[sp] = 2; i += 3; continue }
          if (two == "$(") { push("sub"); i += 2; continue }
          if (c == "`") { push("bq"); i++; continue }
          i++; continue
        }
        # unquoted: top level, $( ... ), ( ... ), ` ... `
        if (c == "\\") { i += 2; continue }
        if (c == "\047") { push("sq"); i++; continue }
        if (c == "\"") { push("dq"); i++; continue }
        if (c == "`") { if (k == "bq") pop(); else push("bq"); i++; continue }
        if (three == "$((") { push("arith"); ad[sp] = 2; i += 3; continue }
        if (two == "((") { push("arith"); ad[sp] = 2; i += 2; continue }
        if (two == "$(") { push("sub"); i += 2; continue }
        if (c == "(") { push("sub"); i++; continue }
        if (c == ")") { if (k == "sub") pop(); i++; continue }
        if (c == "#") {
          prev = (i == 1) ? " " : substr(line, i - 1, 1)
          if (isblank(prev) || ismeta(prev)) return
          i++; continue
        }
        if (three == "<<<") { i += 3; continue }
        if (two == "<<") {
          j = i + 2; dash = 0
          if (substr(line, j, 1) == "-") { j++; dash = 1 }
          while (j <= n && isblank(substr(line, j, 1))) j++
          d = ""; quoted = 0
          while (j <= n) {
            c = substr(line, j, 1)
            if (isblank(c) || ismeta(c)) break
            if (c == "\\") { d = d substr(line, j + 1, 1); j += 2; quoted = 1; continue }
            if (c == "\047" || c == "\"") {
              q = c; j++; quoted = 1
              while (j <= n && substr(line, j, 1) != q) { d = d substr(line, j, 1); j++ }
              j++; continue
            }
            d = d c; j++
          }
          if (d != "") { delim[++nd] = d; dquoted[nd] = quoted; ddash[nd] = dash }
          i = j; continue
        }
        i++
      }
    }
    # A line ending in an odd number of backslashes continues on the next
    # one -- except inside a heredoc whose delimiter was quoted, where
    # bash keeps the backslash and the line break as data.
    {
      if (held != "") { $0 = held $0; held = "" }
      odd = (match($0, /\\+$/) && RLENGTH % 2 == 1)
      if (xjoin != "") { xline[++nx] = xjoin $0; xjoin = "" }
      if (odd && !(inbody && dquoted[cur])) {
        # A `#` may start a comment, which ends at the newline whatever
        # the backslash says. Keep the line as it is and add the joined
        # reading as an extra line, so either reading is analyzed.
        if (!inbody && $0 ~ /(^|[[:space:];&|(])#/) xjoin = substr($0, 1, length($0) - 1)
        else { held = substr($0, 1, length($0) - 1); next }
      }
      line[++nl] = $0
      if (cur <= nd && nd > 0 && inbody) {
        body[nl] = 1; hd[nl] = hdbase + cur
        # Without a quoted delimiter the shell still expands $( ) and
        # backticks inside the body, and a substitution can span lines,
        # so such a body is analyzed whole.
        if (!dquoted[cur] && ($0 ~ /\$\(/ || $0 ~ /`/)) livehd[hdbase + cur] = 1
        # As bash does: the whole line, minus leading tabs for <<-.
        t = $0; if (ddash[cur]) sub(/^\t+/, "", t)
        if (t == delim[cur]) {
          cur++
          if (cur > nd) { inbody = 0; hdbase += nd; nd = 0 }
        }
        next
      }
      scan($0)
      if (nd > 0) { inbody = 1; cur = 1 }
    }
    END {
      if (held != "") { line[++nl] = held; body[nl] = inbody }
      keep = inbody   # an unterminated heredoc: strip nothing
      if (!keep) {
        for (i = 1; i <= nl; i++) {
          if (body[i]) continue
          # Judge the line both as written and after quote removal, so
          # a quoted program name (`"bash" <<EOF`) still counts.
          # And with redirections removed: `<<EOF bash` runs bash.
          u = line[i]; gsub(/["\047\\]/, "", u)
          if (keep_line(line[i]) || keep_line(u) || keep_line(unredir(line[i])) || keep_line(unredir(words(line[i])))) keep = 1
        }
      }
      # A kept body may be run by a shell that joins continuations even
      # where the outer one did not (a quoted delimiter), so join there.
      pend = ""
      for (i = 1; i <= nl; i++) {
        if (!(keep || !body[i] || livehd[hd[i]])) continue
        l = line[i]
        if (body[i]) {
          if (pend != "") { l = pend l; pend = "" }
          if (match(l, /\\+$/) && RLENGTH % 2 == 1) { pend = substr(l, 1, length(l) - 1); continue }
        } else if (pend != "") { print pend; pend = "" }
        print l
      }
      if (pend != "") print pend
      if (xjoin != "") print xjoin
      for (j = 1; j <= nx; j++) print xline[j]
    }
  ')
  # The inside of every quoted string, as lines of their own: a string
  # run by `bash -c` / `eval` has its own quoting (`bash -c 'git -c
  # "a=b c" "commit"'`), which the views below then take apart.
  text=$(printf '%s\n' "$text"; printf '%s\n' "$text" | awk '{
    l = $0
    while (match(l, /\047[^\047]*\047|"([^"\\]|\\.)*"/)) {
      print substr(l, RSTART + 1, RLENGTH - 2)
      l = substr(l, RSTART + RLENGTH)
    }
  }')
  # Views: as written; quotes and backslashes deleted (`g"it" 'commit'`,
  # `bash -c "git commit"`); shell words, blanks inside quotes turned
  # into `_` so a quoted value keeps its word boundaries (`-c 'a=b c'
  # "commit"` -> `-c a=b_c commit`).
  # Each view is printed line by line and then once more as one line
  # (newlines read as `;`) for constructs that span lines (`git -C
  # "$(<NL>pwd<NL>)" push`); views are never joined to each other.
  local view
  for view in \
    "$text" \
    "$(printf '%s\n' "$text" | tr -d "\"'\\\\")" \
    "$(printf '%s\n' "$text" | awk -v REDIR="$CS_REDIR" "$CS_AWK_FUNCS"'{ print words($0) }')"; do
    # as is, then with redirections removed: `git 2>&1 commit`
    for view in "$view" "$(printf '%s\n' "$view" | awk -v REDIR="$CS_REDIR" "$CS_AWK_FUNCS"'{ print unredir($0) }')"; do
      printf '%s\n' "$view"
      printf '%s\n' "$view" | awk 'NF { flat = flat $0 "; " } END { print flat }'
    done
  done
}

# cmd_match <ERE> -- true if the ERE matches any line of the views of the
# command on stdin. Case-insensitive: macOS resolves `GIT` to git.
cmd_match() {
  grep -iEq -- "$1"
}

# Building blocks for the hooks' patterns. S = one blank; B = what may
# stand left of a program name (start, a blank, a separator, a quote,
# `$(`, a backtick, a brace); P_PREFIX = an optional directory, so
# `/usr/bin/git` counts; X = one shell word with its quoting intact.
CS_S='[[:space:]]'
CS_B='(^|[[:space:];&|()`{}!<>"'"'"'])'
CS_P_PREFIX='([^[:space:];&|()`<>"'"'"']*/)?'
CS_X='("([^"\\]|\\.)*"|'"'"'[^'"'"']*'"'"'|`[^`]*`|\\.|[$<]\(([^()]|\(([^()]|\([^()]*\))*\))*\)|[^[:space:];&|()<>"'"'"'`\\])+'
# An option followed by substitutions nested deeper than X takes apart
# (two levels): the words after it are unknowable, so the hooks look
# for a verb anywhere after it.
CS_OPAQUE_OPT='[[:space:]]+-.*(([$<]\(.*){4}|[$<]\([^)]*["'"'"'`])'
# End of a verb word: a blank, a separator, a quote, a backtick, or EOL.
CS_END='([[:space:];&|()<>`"'"'"']|$)'
# Command position: the start of a simple command, after any VAR=value
# prefixes and a few transparent wrappers.
CS_CMDPOS='(^|[;&|()`{!]|(^|[^[:alnum:]_.-])(if|then|else|elif|do|while|until|time|coproc)[[:space:]])[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|(command|builtin|exec|env|nohup|nice|sudo|doas|xargs)([[:space:]]+-[^[:space:]]+)*)[[:space:]]+)*'
# A command-position word holding an expansion (`$GIT`, `"$(which git)"`,
# `g$'i't`): the program it runs is unknowable here.
CS_DYN_PROG="${CS_CMDPOS}"'(["'"'"']?`|[^[:space:];&|<>`]*[$])'
