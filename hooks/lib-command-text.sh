#!/usr/bin/env bash
# Shared command-text helpers for gates that read a Bash/PowerShell command string.
#
#   command_without_heredoc_bodies   stdin -> stdout, heredoc BODIES removed (opener kept,
#                                    terminator dropped, everything after it kept)
#   command_text_stripped            stdin -> stdout, the above PLUS single-quoted spans
#                                    removed and double-quote characters dropped
#   command_scan_region "<command>"  prints the text a WRITE/DEPLOY gate should judge
#
# --- command_scan_region: the heredoc question, answered once ---------------------------
# Heredoc bodies are DATA by default: a commit message or skill edit that merely DESCRIBES a
# hazard must not self-deny.
# Ten gates each did this with their own
# `head_region="${command%%<<*}"`, and every one of them was wrong the same way -- that
# strips from the FIRST `<<` to the END of the command, which deletes not just the heredoc
# body but every command after the terminator too. So
#     cat > x.sh <<'EOF'
#     <the write>
#     EOF
#     bash x.sh
# left the gate looking at `cat > x.sh` and nothing else. Confirmed by replay 2026-09-15:
# three write gates silently allowed a production write in that shape (inline form denied),
# and two deploy gates had already been bypassed by it live the same morning.
# The harness's own style gates push commands INTO this shape (see lib-scan-script-refs.sh's
# header), so it is the normal case, not an exotic one.
#
# Rule: remove the heredoc bodies, then look at what is LEFT -- opener, terminator's line
# and everything after it. If that remaining text RUNS a file (bash/sh/pwsh/powershell
# <path>), the command both wrote and executed something in one step, and the body counts
# as code: return the whole command. Otherwise the body stays data: return the text without
# it. A documentation edit never executes what it wrote, so this separates the two without
# reopening the self-denial trap. The run-check is done on the body-free text on purpose --
# a commit message that SAYS "run bash x.sh" must not promote its own body.
#
# Do NOT use command_text_stripped for a write gate: it also strips single-quoted spans, and
# the Mongo/psql write lives inside a single-quoted `--eval` string.
#
# --- command_text_stripped: fixture text is not an invocation ----------------------------
# Removes heredoc bodies and single-quoted spans; keeps double-quoted spans with the quote
# characters dropped, because real invocations routinely live in one (`bash "$R/x.sh"`).
# Known, accepted escape: an invocation whose whole path is single-quoted is not seen.
# Consumers: foreign-worktree-changes-gate.sh, git-commit-scope-gate.sh and others.
#
# The awk deliberately contains NO quote characters of its own -- the heredoc terminator is
# isolated positionally and then scrubbed to word chars, which sidesteps both the shell
# quoting mess and the `\"`-in-a-bracket-expression warning gawk prints to stderr (a hook
# must stay silent on stderr).
command_without_heredoc_bodies() {
  awk '
    BEGIN { term = "" }
    {
      line = $0
      if (term != "") {
        t2 = line; sub(/;[ \t]*$/, "", t2); gsub(/^[ \t]+|[ \t]+$/, "", t2)
        if (t2 == term) { term = "" }
        next
      }
      p = index(line, "<<")
      if (p > 0) {
        tok = substr(line, p + 2)
        sub(/^-/, "", tok); sub(/^[ \t]+/, "", tok); sub(/[ \t].*$/, "", tok)
        gsub(/[^A-Za-z0-9_]/, "", tok)
        if (tok != "") { term = tok }
      }
      print line
    }'
}

command_text_stripped() {
  command_without_heredoc_bodies | sed -e "s/'[^']*'//g" | tr -d '\042'
}

# claude_dir_write_candidates <command-text>: every WRITE-shaped path under a `.claude` dir the
# command names, one per line, unexpanded ($HOME/~ left as typed). A plain read never matches.
# ONE parser, shared by every gate that needs to know where a command writes under `.claude`.
# Two shapes, `\K` resets the match start past the operator so the captured candidate is just
# the path (avoids PCRE's fixed-width lookbehind limit, since `>` and `>>` differ in width):
#   1. redirect:      `>` or `>>` followed by a path
#   2. write command: touch/mkdir/mv/cp/tee, then a path later in the same segment
# Path may be quoted ("$HOME/..." or '$HOME/...') -- \K after an optional quote so the quote is
# never part of the candidate, and the char class excludes quotes/whitespace/separators so a
# trailing quote can't leak in either. grep -oP keeps this to a few forks, not one per token.
# Callers pass command_scan_region's output (heredoc bodies are DATA, not commands).
claude_dir_write_candidates() {
  local head_region="$1" path_pat
  path_pat="[\"']?\K(\\\$HOME|~|[A-Za-z]:|/[a-zA-Z])[^\\s;&|\"']*\\.claude[^\\s;&|\"']*"
  { printf '%s' "$head_region" | grep -oP ">{1,2}\s*${path_pat}" 2>/dev/null
    # TWO greps, not one: a single non-greedy `\b(verb)\b[^;&|]*?${path_pat}` stops at the
    # FIRST .claude path after the verb -- for `cp`/`mv` that is the SOURCE, and the
    # DESTINATION was never examined at all. Confirmed real miss (2026-09-01): `cp $HOME/.claude/settings.json $HOME/.claude/settings.json.bak` was
    # ALLOWED, because the allowlisted source cleared the check and the loop
    # never saw the new file being created. So: isolate the segment from the write verb
    # onward, then extract EVERY .claude path in it. Testing all of them can deny on a
    # source that is itself clutter -- a confusing message, never a wrong outcome, and
    # far better than the silent miss in a gate that fails open everywhere else.
    printf '%s' "$head_region" | grep -oP "\b(touch|mkdir|tee)\b[^;&|]*" 2>/dev/null \
      | grep -oP "${path_pat}" 2>/dev/null
    # cp/mv: only the LAST path is a destination. Testing the source too denied the
    # `mv` that was REMOVING a stray top-level file (its source is, by definition, the
    # clutter this gate names) -- the gate blocked its own remediation (2026-09-18).
    printf '%s' "$head_region" | grep -oP "\b(mv|cp)\b[^;&|]*" 2>/dev/null \
      | while IFS= read -r seg; do printf '%s' "$seg" | grep -oP "${path_pat}" 2>/dev/null | tail -1; done
  } | sort -u
}

command_scan_region() {
  local cmd="$1" nobody
  case "$cmd" in
    *'<<'*) ;;
    *) printf '%s' "$cmd"; return 0 ;;
  esac
  nobody="$(printf '%s' "$cmd" | command_without_heredoc_bodies)"
  if printf '%s' "$nobody" \
       | grep -qE '(^|[;&|)[:space:]])(bash|sh|pwsh|powershell)([.]exe)?[[:space:]]+[^-[:space:]]'; then
    printf '%s' "$cmd"
  else
    printf '%s' "$nobody"
  fi
}
