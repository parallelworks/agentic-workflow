# PreToolUse approval gate for pw code

A `PreToolUse` hook that **blocks git state-changes (`git add`/`commit`/`push`
and friends), test runs, `pw ssh` remote-shell invocations, and recursive
deletes of shared container directories until you explicitly approve them.**
It is enforced by `pw code` itself (exit code 2), not merely suggested to the
model, so it holds regardless of what the agent decides to do.

Reference: https://parallelworks.com/docs/ai/code/hooks

## Why a hook and not an instructions file

Instruction files are context the model may or may not follow. A `PreToolUse`
command hook that exits 2 blocks the tool call before it runs. This gate uses
exit 2 rather than JSON output so it cannot fail open.

## What it blocks / allows

- BLOCKS (exit 2): `git add|commit|push|merge|rebase|reset|tag|cherry-pick|am|rm|apply|stash`,
  test runners: `pytest`, `py.test`, `python -m pytest|unittest`, `npm/yarn/pnpm/bun (run) test`,
  `make/just … test`, `go test`, `cargo test`, `tox`, `nox`, and `pw workflows run`,
  any `pw ssh <cluster> ...` remote-shell invocation (closes the workaround of
  routing a gated command through a remote shell), and `rm -rf` (or similar) of
  a shared CONTAINER directory such as `~/pw`, `~/pw/jobs`, `~/.config/agents`,
  `~/.config/pw`, `~/`, `/tmp`, or `/` (deleting a named child underneath, e.g.
  `~/pw/jobs/my-run`, is still allowed).
- ALLOWS (exit 0): read-only git (`status`, `log`, `diff`, `branch`, `show`),
  other `pw` subcommands (e.g. `pw status`, `pw jobs`), and everything else.
- FAILS CLOSED: if the command can't be parsed, it blocks. Uses `jq` when
  present; falls back to a `sed` extractor when `jq` isn't installed.

## Install (one time)

Either run `./deploy-hook.sh` from this directory, or do it by hand:

```bash
mkdir -p ~/.config/agents/hooks
cp require-approval.sh ~/.config/agents/hooks/require-approval.sh
chmod +x ~/.config/agents/hooks/require-approval.sh
```

Then add the hook to the **vendor-neutral user settings file**,
`~/.config/agents/settings.json`. If the file doesn't exist, create it with
exactly the contents of `settings-hook-snippet.json`. If it exists, add the
`PreToolUse` matcher group to its `"hooks"` block.

> Why this file: pw code also has `~/.config/pw/code.json`, which is seeded
> from `~/.config/agents/settings.json` on first access. Hooks are always read
> live from the vendor-neutral file, so the gate keeps working there.
>
> Put the hook in **one** file only. Hooks are additive across every settings
> layer, so a copy in both files runs twice.
>
> Keep it user-level. Project hooks (`<workspace>/.agents/settings.json`) stay
> inert until trusted with `/hooks trust`, and any later edit re-gates them.

## Load it

pw code does not watch settings files. After editing, either start a new
`pw code` run or run `/hooks reload` in the current session.

## Verify it loaded (do this once after install)

1. **`/hooks`** — you should see a `PreToolUse` entry, matcher `Bash`, type
   `command`, timeout 10s, sourced from `~/.config/agents/settings.json`,
   pointing at `require-approval.sh`. Confirm it is listed **once**.
2. **Confirm the payload shape.** The pw code docs don't document the Bash
   tool's input fields; this script assumes `.tool_input.command`. Launch with
   `PW_HOOK_DEBUG=1 pw code`, ask the agent to run `ls`, then inspect
   `/tmp/pw-hook-payload.json`. If every Bash call is blocked with
   "empty Bash command string", the field name differs; update the extractor.
3. **Block path (git).** Ask the agent to run `git status && git add -n .`.
   It should be blocked. A plain `git status` should not be.
4. **Block path (pw ssh).** Ask it to run `pw ssh aws echo hi`. Blocked.
5. **Block path (protected rm).** Ask it to run `rm -rf ~/pw`. Blocked.
   `rm -rf ~/pw/jobs/my-run` should not be.
6. **Allow path.** Ask it to run `ls`. It should proceed normally.

In the default `accept-edits` permission mode, pw code also prompts you before
each shell command. The hook runs before that prompt; a blocked command never
reaches it.

You can also test the script directly without pw code:

```bash
echo '{"tool_name":"Bash","tool_input":{"command":"git add ."}}' \
  | ~/.config/agents/hooks/require-approval.sh; echo "exit=$?"   # expect 2
echo '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
  | ~/.config/agents/hooks/require-approval.sh; echo "exit=$?"   # expect 0
```

## How to approve a blocked command

The gate is deny-by-default. Approval is set in the environment `pw code` is
launched with (either `PW_APPROVE_*` or the original `CLAUDE_APPROVE_*` names):

- Git writes:              `PW_APPROVE_GIT=1`
- Test runs:               `PW_APPROVE_TESTS=1`
- pw ssh:                  `PW_APPROVE_SSH=1`
- Protected-dir rm:        `PW_APPROVE_RM=1`
- Everything (escape):     `PW_APPROVE_ALL=1`

Pattern: exit pw code, relaunch with e.g. `PW_APPROVE_TESTS=1 pw code`, let
the action run, then relaunch without it to re-arm the gate. The agent cannot
grant itself approval: an `export` inside its Bash call never reaches the
already-running hook's parent environment.

## Turn it off

- Set `"disableAllHooks": true` in a user-level settings file
  (`~/.config/agents/settings.json` or `~/.config/pw/code.json`), then
  `/hooks reload`. It is honored from the user layer only.
- Or remove the `PreToolUse` matcher group from your settings file.
