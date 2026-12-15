---
name: bash-command-correctness
description: A Bash/PowerShell command RAN but output was wrong, empty, truncated or corrupted, or it edited the wrong file (git-bash on Windows). Use when output is empty or garbled, a heredoc or here-string didn't land as written, a backgrounded job's log is empty, `ps | grep` for a process's args finds nothing, a path handed to a native exe (aws.exe, jq.exe) or to node was mangled or ENOENT'd, non-ASCII became ? or a replacement char, `python3` errored, or BEFORE any in-place edit (`sed -i`, `perl -i`) on a `~/.claude/` path.
---

# Bash command correctness (git-bash on Windows)

Command ran, output wrong. This file = the machine lies to you quietly.

Mostly prose, no gate behind it: read before assuming your command did what it looks like it did.
Gate-backed: `inplace-edit-gate.sh`.

## Native exes mangle `/`-leading args (`MSYS_NO_PATHCONV=1`)

git-bash rewrites any arg starting with `/` into a Windows path before a **native** exe
(`aws.exe`, `jq.exe` — not MSYS programs) sees it. Symptom: baffling errors on values that
obviously match (AWS "must satisfy regular expression pattern").

Fix: `MSYS_NO_PATHCONV=1` on the call. Pipelines: each command gets its own env — prefixing only
the first doesn't protect a downstream `jq --arg`; `export` once at the top of the script that
needs it. Never export session-wide: another native exe (e.g. `jq.exe` opening a config path) then
gets the same mangled `/c/...` and fails. Under it: `curl.exe -o /dev/null` → curl 23 AFTER a
successful request (reads as failure), `jq.exe /c/x.json` → cannot open. Use shell redirects
(`> /dev/null`, `jq . < /c/x.json`) or `cygpath -m` paths (2026-12-08).

## A value read out of `jq` carries `\r` — strip it before a native exe sees it

Sibling of the above, different cause. `jq`'s output here is CRLF, so
`while read -r x; do … done < <(… | jq -r '.foo[]')` leaves a trailing `\r` on every value.
Feed that to a native exe and the error names anything but whitespace — an ECS task ARN with
a trailing `\r` gives AWS "Invalid identifier: Unexpected number of separators", and the
stripped-to-bare-id form gives "taskId length should be one of [32,36]" (a 32-char id plus
`\r` is 33). Cost 20 minutes in `verify-qa-deploy.sh` (2026-09-15).

Fix: `| tr -d '\r'` on the value, not just on the pipeline's final output, and build the
arg list as a quoted array (`"${arr[@]}"`) rather than an unquoted string.

Same trap, other producers: Windows `python -c 'print(...)'` and `aws ... --output text` also
emit CRLF. `ids=$(python ...)` + `for id in $ids` -> every id but the LAST keeps `\r`
(`$(...)` strips only the final newline) -> AWS `ValidationException ... regular expression
pattern` on all but one; looks like a partial success (2026-12-10, lambda remove-permission
18 of 19 rejected; ARN with `\r` -> "is not a valid load balancer ARN").

## jq 1.5 here: `error()` exits 0; non-ASCII literal in `split`/`index` never matches

- `jq '… error("x") …' > out` prints the error, exits **0** → `set -e`, `||`, `if` never fire,
  next step runs on empty output (2026-11-06: PUT sent empty PR body → 400). Check output, not
  status: `jq -e '<shape test>' out.json || exit 1`.
- `split`/`index` with a non-ASCII literal (emoji, en dash) → silent no-match (`split` = 1 part).
  Splice such text in perl on bytes (`index`/`substr`); jq only wraps result (`jq -Rs '{d: .}'`).
- Line-by-line `jq -R` (no `-s`), also `fromjson?` on raw input: prints NOTHING, exit 0, on a file or a
  pipe (2026-11-11, a Stop hook's transcript scan matched zero lines). Pre-filter lines in the shell
  (`grep`/`sed`) and hand jq whole JSON lines, or slurp with `-Rs`.
- `with_entries`/`from_entries` turn a `false` value into **null** (built with `//`). Re-sending a
  config through `with_entries(select(.value != null))` nulls every `false` setting (2026-11-27:
  Cognito client payload, CLI refused it). Use `to_entries | map(select(.value != null)) |
  map({(.key): .value}) | add`, then diff payload vs source before any write.
- No `todate`: `date -u -d "@$((ms / 1000))" +%FT%TZ` in the shell instead.

## `IFS=$'\t' read` COLLAPSES runs of tabs — empty column shifts every later field left

Tab is whitespace-class in `IFS`. `read -r a b c d` on `1\tgate.sh\t\tPATS` gives
`c=PATS`, `d=""` — not `c=""`, `d=PATS`. Non-whitespace separators (`:`) do NOT collapse;
tab/space/newline do.

Bites TSV state files with an optional middle column. Silent: no error, fields just slide.
Cost 4x of a perf win in `dispatch.sh` (2026-09-18) — needle landed in the args slot, every
gate read as "no needle, always run", still denied correctly so a smoke test passed.

Fix: never write an empty column — placeholder (`-`) and translate on read. Not `IFS=$'\t'`
alone. Writer and reader must agree, so put the rule in both headers.

Secret in a later column = LEAK: jq `@tsv` of `[name, scope, value]` with empty scope slid the
value into a printed column -> live key in transcript (2026-11-11). Hashing/redacting a secret
column → `jq` does it in-filter (or `-` placeholder for empties), never a `read` split after.

## Paths to `node` — convert them; and `node -e` shifts argv

Two footguns, each hit twice in one session (2026-08-18).

**1. POSIX paths.** `node` resolves `/tmp/x` and `/c/Users/...` against the drive root
(`C:\tmp\x`, `C:\c\Users\...`) → `ENOENT`. Convert anything passed to node:
```bash
to_win() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
node script.js "$(to_win "$dir/file.json")"
```
`cygpath -m` emits `C:/...`, accepted by bash, node, `aws`, `unzip`. `mktemp -d` output needs it
too. Flip side of the section above: under `MSYS_NO_PATHCONV=1` (needed so an `s3://` URI
survives) the **local** path of an `aws s3 cp` also stops being translated and the download lands
in a bogus relative dir — pass the local side as `$(to_win ...)`.

Same for any `file://` **parameter** value, not just `s3`: `aws secretsmanager put-secret-value
--secret-string "file:///tmp/tmp.X"` dies `Unable to load paramfile ... No such file or directory`
even though the file is there — aws.exe cannot see the MSYS mount. `file://$(to_win "$tmp")`.

**`aws` S3 read short or empty, exit 0.** `--query` runs PER PAGE under auto-pagination:
`length(Contents)` / `sort_by` print one result per 1000 keys, not one total. Count with
`--query 'Contents[].Key' --output text | tr '\t' '\n' | grep -c .`; sort in `jq`.
`aws s3 cp --recursive s3://b/<partial-key>` (prefix not ending at a `/`) copied NOTHING, exit 0
(2026-11-07) — S3 access-log keys (`<bucket>YYYY-MM-DD-…`) have that shape. List keys with
`s3api list-objects-v2 --prefix`, fetch per key or sample; `--exclude '*' --include` lists the WHOLE bucket.

**2. `node -e` has no script-path argv element.** `node file.js a b` → `argv = [execPath,
scriptPath, a, b]` (user args from index 2). `node -e '...' a b` → `[execPath, a, b]` (from index
**1**). Reusing `const [,,a,b] = process.argv` in a `-e` one-liner shifts every arg by one.
Symptom is an `ENOENT` naming a *later* argument — reads like a missing file, not an off-by-one.

Args involved → use a real script file: normal argv, and analysable by the classifier (Rule 0).

## Large OR escape-heavy content → Write tool, not a bash heredoc

Large heredoc gets silently mangled/truncated mid-file. Substantial one-off script (Playwright,
Python, whatever) → Write tool, then execute the file.

**Size is not the only trigger — backslashes lose a level even in a short quoted heredoc.**
A regex char class written `[.\\[\\]]` landed as `[.\[\]]`, so the program was invalid; the
error was swallowed by a `2>/dev/null` and the function just returned nothing. Anything with
regex escapes, `\n`, or nested quoting → Write tool. For a jq program specifically, put it in
its own `.jq` file and use `jq -f`: one reading, no shell layer to lose an escape in.

## Long background run → redirect to a log, never pipe to `tail`/`head`/`tr`

`cmd ... | tail -20 &` buffers: nothing readable while it runs, everything lost if it's killed or
dies. Cost ~40 min across three occurrences in one session — a 20-min mutation pass died twice
leaving a 0-byte file, then a WSL probe piped to `tr` hung with an empty log.

Use `cmd > scratch/x.log 2>&1`, then read/`Monitor` the log. `grep --line-buffered` is fine (it
flushes per line).

**Don't wait on that log with `[ -s "$log" ]`.** Under `2>&1` the first stderr line (a git CRLF
warning, a pip notice) makes the file non-empty while stdout is still block-buffered and empty, so
an `until [ -s ... ]` gate fires instantly and whatever reads the log next finds nothing. Wait on
the actual finish signal: grep for the run's own summary line, or just let the background task's
completion notification arrive.

Also: don't edit a script while a background run of it is executing — bash re-reads the file at
stale byte offsets. Confirmed: a mid-run edit killed a mutation pass with exit 2, a parse error.

## Stopping a background task does NOT kill the shell it started

`TaskStop` kills the task wrapper; the `bash` it spawned, and that bash's own children, keep
running. Confirmed three times on 2026-09-14 (a stalled grep, a mutation run, a gate-suite
run) -- one kept forking for 20+ min after being "stopped", and the user had to flag it twice.

After a TaskStop on anything long, confirm it actually died, and reap by command pattern:

```powershell
Get-CimInstance Win32_Process -Filter "Name='bash.exe'" |
  Where-Object { $_.CommandLine -like '*<script-name>*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
```

Is it running? git-bash `ps` prints NO arguments -> `ps -ef | grep '<args>'` always empty = false "not running".
Check with the query above, `Select-Object ProcessId, ParentProcessId, CommandLine` in place of `Stop-Process`.

## `grep PATTERN $(find ...)` hangs forever when find matches nothing

Command substitution vanishes → grep has no file args → grep reads STDIN → blocks forever. Tool call
never returns, no output, no error. Confirmed 2026-09-14: a `grep -l ... $(find ~/.claude/debug
-newermt ...)` probe ran 10+ min on a `find` that legitimately matched zero files.

Fix: `</dev/null` on the grep, or `find ... -exec grep -l PATTERN {} +` (no-match → no exec at all).
Same trap for any stdin-reading filter fed by `$(...)`: `awk`, `sed`, `wc`.

## `grep -v ... || fallback` defeats itself on full dedup

`grep -v`/`grep -vFxf` exits 1 when EVERY line is filtered out — same exit code as "no
match" for any other reason. A `... | grep -vFxf seen.txt || printf '%s\n' "$all"` fallback
meant for a missing/broken file also fires on the "fully deduped, nothing new" case, silently
reprinting the whole input and defeating the dedup every time. Caught in a dry-run test
before it reached a real schedule (a scheduled monitor, 2026-08-25) — would have re-pinged
on every single run otherwise. Fix: don't fallback on grep's exit code; guarantee the seen-file
exists first (`touch`) so `-f` never errors, and drop the `||`.

## `Test-Path` says False for "access denied", same as "not there"

Any existence probe on a path inside a dir you cannot LIST reads as absent. `Test-Path`,
`[IO.File]::Exists`, `-f`: all False, no error. So "file gone" and "you're not admin" are
indistinguishable — and `Get-ChildItem -ErrorAction SilentlyContinue` hides the difference
too, returning empty for a denied dir exactly like an empty one.

Absence needs a listing with errors SURFACED: `Get-ChildItem $d -Force -ErrorAction Stop`
in a try/catch, and report `UnauthorizedAccessException` as UNKNOWN, never as absent.

Bit me 2026-09-01: reported a PanGPS crash dump "still on disk" under
`C:\ProgramData\...\WER\ReportArchive\` off that False plus a second error — WER Event
1001's attached-file list names what WER held AT REPORT TIME, not what survives (dump
lives in `ReportQueue`, purged after upload). Two independent false-positives for "the
artifact exists". Told the user to offer it to vendor support; it was not there.

## PowerShell here-strings (`@'...'@`) are a parse no-op in the Bash tool

Wrong shell → `@` lands in the string. A commit message passed that way committed with subject
`@ PROJ-...`; the ticket gate saw the ref and let it through. Bash tool multi-line string →
heredoc (`-F - <<'EOF'`). Each tool takes its own syntax.

## `python`, not `python3`

`python3` here resolves to the Microsoft Store stub and errors out.

## `[ -f x ]`, not `test -f x`

User profile aliases `test` (`<service-alias> && ng test`) → inline `test -f` errors `Unknown argument: f`. Scripts unaffected.

## Non-ASCII in a bash argument silently corrupts

Console codepage 437, not UTF-8. An em dash, curly quote or emoji typed as a literal character
inside a bash argument is mangled **before the command runs** (`—` → replacement char, `🤖` →
`??`). `jq -n '"—"'` does not save you — corruption happens in the argument, upstream of jq.
Nor does an escape: jq 1.5rc1 emits U+FFFD for `"—"` too (2026-11-11). Fixture JSON with
non-ASCII → heredoc / Write tool, never built by jq.

Recipe: write the text with the **Write tool** (not shell redirection), then build JSON from that
file with `jq -Rs`. Applies to all outbound non-ASCII: commit messages, Jira/Confluence bodies,
Slack messages.

**Same trap on the way OUT of python: its stdout here is the ANSI codepage, not UTF-8.** An
em dash printed by a script became a byte the next `json.load` rejected. First lines of any
python that emits text: `sys.stdout.reconfigure(encoding="utf-8")` (same for `stderr`). This
also means a bash-side string compare of non-ASCII taken from `python -c` fails on the harness,
not on the code under test — compare inside python and print an ASCII verdict.

## `sed -i` DESTROYS a symlink — never on a `~/.claude/` path

Every file under `~/.claude/` is a SymbolicLink into `claude-harness` (dirs are Junctions).
`sed -i` writes a temp file and **renames it over the target**; rename replaces the link with a
standalone file. Edit lands outside the repo, git sees nothing, copies diverge silently.

Confirmed live 2026-08-17 on `harness-gaps.md`: `sed -i` "succeeded", file held the new text,
`git status` clean, `Get-Item` showed `LinkType` empty. **Gate-backed**: `inplace-edit-gate.sh`.
**Worse on a file a running process holds open** (background `bash script.sh` keeps its script
open): rename failed `Permission denied`, original GONE, temp gone too (2026-12-09, job-tmp
script, not a link). Stop the process first, then Edit/Write.

Use the **Edit tool**, or write through the resolved repo path. Suspect it whenever an edit appears
to work but `git status` shows the file clean:

```bash
# is it still a link?
powershell -c "(Get-Item '$HOME/.claude/<file>' -Force).LinkType"
# repair: content to repo first, then re-link
powershell -c "Copy-Item <local> <repo> -Force; Remove-Item <local> -Force;
  New-Item -ItemType SymbolicLink -Path <local> -Target <repo>"
```


## `GROUPS=(...)` is a silent no-op — bash reserves the name

`GROUPS` = bash's own array of the user's numeric group ids; assigning to it does nothing, no
error. `${GROUPS[@]}` then expands to gids (2026-12-09: aws got them as replication-group ids,
every poll `InvalidParameterValue`). Name script arrays anything else (`RGS`, `IDS`).

## Probing a variable prints it

- **`${VAR:-x}` / `${VAR:+x}` print the VALUE**, not set-ness -- one such "probe" echoed a token into a transcript (2026-09-03). Set-probe is `[ -n "$VAR" ] && echo yes || echo no`.
