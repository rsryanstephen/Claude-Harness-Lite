---
name: grep-usage
description: How to search file content without risking a memory-blowup grep process -- use before running a raw bash grep/find, or whenever deciding how to scope a recursive text search across a repo or directory tree.
---

# Searching file content safely

Confirmed real: unscoped recursive `grep -r` over binary build output (bin/obj DLLs,
`.git` objects) drives `grep.exe` to 6GB+ RAM.

## Prefer the `Grep` tool over raw bash `grep`/`rg`

It's ripgrep-backed — skips binaries automatically, respects `.gitignore`,
`head_limit`/`glob`/`type` bound the result size. This is the default, not a fallback.

**`rg` = shell FUNCTION in the Bash tool, not a binary on PATH** — wraps Claude Code's bundled
ripgrep (`ARGV0=rg ~/.local/bin/claude.exe`). Works inline; inside `bash script.sh` →
`rg: command not found`, silently 0 hits if stderr hidden (2026-12-10). In a script, first line:
`rg() { ARGV0=rg "$HOME/.local/bin/claude.exe" "$@"; }`. Never suggest installing it. Options
(`--glob`) go BEFORE `--`: after it they become paths, filter dropped.

## A NEGATIVE result is not proof — check it before acting on it

  unknown). Before "nothing references X" backs a removal or a no-bug verdict, re-run it as
  `grep -rnI --include=<ext> <pattern> <dir>`.
- "Does X exist in repo Y" = a BRANCH question, not a working-tree one: shared main clones sit on
  whatever branch the last session left (search was on a hotfix, 78 commits behind). Use
  `git -C <repo> grep -n <pattern> origin/develop -- <paths>`; say so in subagent scan prompts too.

## If a raw `grep` in Bash is genuinely needed

(piping into other shell logic the `Grep` tool can't express)

1. **Always add `-I`** (skip binary files) on any recursive grep — this alone fixes
   the confirmed root cause (binary files buffered as giant single "lines").
2. **Scope to the specific repo/directory actually relevant** — never recurse the
   whole multi-repo `~/Repos/YourRepos` (or any other) root unfiltered.
3. **Exclude build/dependency dirs** if scope can't be narrowed further:
   `--exclude-dir={node_modules,.git,dist,build,.next,out,coverage,bin,obj}`
4. Prefer `--include="*.ext"` over excluding when you know the target file type —
   narrower is safer than broader-with-exclusions.

A mechanical hook (`grep-memory-gate.sh`) denies a recursive grep missing `-I` — if
you hit that, add the flag rather than finding a way around the check.

## `~/.claude/skills` and `~/.claude/hooks` are junctions — walking `~/.claude` skips them

Scope a harness-wide sweep to `~/.claude/skills`, `~/.claude/hooks`, etc. directly, or
to the real repo path (`~/Repos/YourRepos/claude-harness`) — a walk rooted at
`~/.claude` silently returns 0 hits from either junction (missed refs, not an error).
