#!/usr/bin/env bash
# PreToolUse hook (EnterWorktree). Denies switching the session into a worktree OUTSIDE
# <repo>/.claude/worktrees/ -- Claude Code asks the user for every such "permission-root relocation
# ... a model-supplied worktree outside .claude/worktrees/" (seen 2026-12-02, a session entering
# ~/Repos/YourRepos/.worktrees/service-ui-16093 after worktree-add.sh), and nothing in the harness
# may wait for an approval click (user rule). The rule was prose-only in AGENTS.md ("never
# EnterWorktree on an outside path"); this is its mechanical trigger. A deny fires before the
# prompt, so the agent self-corrects instead.
# Allowed: EnterWorktree with `name` (creates a native tree, no prompt) or a path under .claude/worktrees/.
set -u
payload="$(cat)"
p="$(printf '%s' "$payload" | jq -r '.tool_input.path // empty' 2>/dev/null)"
[ -n "$p" ] || exit 0
case "$(printf '%s' "$p" | tr '\\' '/')" in */.claude/worktrees/*) exit 0 ;; esac
jq -cn --arg p "$p" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "deny",
    permissionDecisionReason: ("EnterWorktree on " + $p + " -- a worktree outside .claude/worktrees/ -- makes Claude Code stop for a MANUAL approval (\"permission-root relocation\"). Do not switch the session: work in that tree by PATH -- `git -C \"" + $p + "\" ...`, absolute paths for Read/Edit/Write, `(cd \"" + $p + "\" && <cmd>)` for a build or test. Same result, no prompt.")
  }
}'
