#!/usr/bin/env bash
# PreToolUse hook (Bash/PowerShell). In a session NOT in auto mode (default or
# acceptEdits), denies a shell command whose only ~/.claude write targets sit under scratch/,
# and tells the agent to write to the session scratchpad instead.
#
# Why: Claude Code guards every `.claude/` path ("protected paths"). Outside auto mode a shell
# redirect there ALWAYS stops for a manual "sensitive file" prompt -- "always allow" doesn't
# stick for shell commands and a PreToolUse `allow` can't skip it (probe, 2026-12-08).
# A PreToolUse DENY does fire first -- the model sees this text
# instead of the prompt -- so the agent self-corrects, like short-path-gate.sh. Auto mode has no
# such prompt (the classifier decides), so the gate stays silent there. The probe also showed the
# payload carries `permission_mode` ("default" | "auto" | ...).
#
# Scope, on purpose narrow: only when EVERY .claude write target is under scratch/ (disposable
# by design, so moving it costs nothing). A command that also writes settings.json,
# a hook or harness-state would prompt wherever its log went, so it is left to the normal flow.
# Write-shaped targets only (redirects, tee/touch/mkdir/cp/mv -- lib-command-text.sh's shared
# parser); a PowerShell Out-File/Set-Content, `${HOME}`, or a path built at runtime is not seen
# and falls through to the prompt, as before. Fails open on anything it cannot parse.
set -u

IFS= read -r -d '' payload || true
case "$payload" in *.claude*scratch*) ;; *) exit 0 ;; esac

{ IFS= read -r mode; IFS= read -r tool; } < <(printf '%s' "$payload" | jq -r '.permission_mode // "", .tool_name // ""' 2>/dev/null)
mode="${mode%$'\r'}"; tool="${tool%$'\r'}"
case "$mode" in default|acceptEdits) ;; *) exit 0 ;; esac
case "$tool" in Bash|PowerShell) ;; *) exit 0 ;; esac

command="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null)"
[ -n "$command" ] || exit 0

. "${BASH_SOURCE[0]%/*}/lib-command-text.sh" 2>/dev/null || exit 0
region="$(command_scan_region "$command")"
candidates="$(claude_dir_write_candidates "$region")"
[ -n "$candidates" ] || exit 0

# The parser only sees .claude paths, so `cp ~/.claude/scratch/a ./a` (a READ out of scratch, no
# prompt) looks like a scratch write. A cp/mv counts only when its LAST argument (the destination)
# is under .claude/scratch/; any other cp/mv destination -> not ours, fail open.
while IFS= read -r seg; do
  [ -n "$seg" ] || continue
  seg="${seg%"${seg##*[![:space:]]}"}"; last="${seg##*[[:space:]]}"; last="${last//[\"\']/}"; last="${last//\\//}"
  case "${last,,}" in */.claude/scratch/*) ;; *) exit 0 ;; esac
done < <(printf '%s' "$region" | grep -oP '\b(cp|mv)\b[^;&|]*' 2>/dev/null)

# Every target must be under <claude-dir>/scratch/ (any spelling: $HOME, ~, C:\, /c/, the D: symlink target).
while IFS= read -r cand; do
  [ -n "$cand" ] || continue
  norm="${cand//\\//}"; norm="${norm,,}"
  case "$norm" in */.claude/scratch/*) ;; *) exit 0 ;; esac
done <<< "$candidates"

where="the session scratchpad (the temp dir Claude Code gave you)"
[ -n "${CLAUDE_JOB_DIR:-}" ] && where="this job's tmp dir (${CLAUDE_JOB_DIR//\\//}/tmp) or the session scratchpad"
jq -cn --arg m "$mode" --arg w "$where" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "deny",
    permissionDecisionReason: ("This session is in " + $m + " permission mode, where Claude Code stops for a MANUAL approval (\"sensitive file\") on ANY shell write under ~/.claude, scratch/ included -- \"always allow\" does not stick for shell commands and no hook can skip it. Write that file to " + $w + " instead; the rest of the command stays the same. (Auto mode has no such prompt: the user can shift-tab to it.) Only throwaway output belongs there: anything a LATER session needs still goes in a durable path outside ~/.claude/scratch.")
  }
}'
