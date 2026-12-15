#!/usr/bin/env bash
# =============================================================================
# require-approval.sh  —  pw code PreToolUse gate
#
# Blocks four classes of Bash command until YOU explicitly approve them:
#   1. git state changes:  git add / commit / push  (and a few close cousins)
#   2. test runs:          pytest, npm/yarn/pnpm test, tox, make test, etc.
#   3. pw ssh:             any `pw ssh <cluster> ...` remote-shell invocation
#                          (closes the workaround of piping a gated command,
#                          e.g. a git write, through a remote shell)
#   4. recursive deletes:  rm -rf (or similar) of a shared CONTAINER directory
#                          (e.g. ~/pw, ~/pw/jobs, ~/.config/agents, ~/, /tmp, /)
#                          — deleting a named child underneath is still allowed
#
# HOW IT BLOCKS: on a match it writes a reason to stderr and exits 2. The
# pw code hooks docs state that for a `command` hook, exit code 2 blocks a
# blockable event, and PreToolUse is blockable. This gate deliberately uses
# exit 2 rather than JSON output so that it cannot fail open.
#
# "APPROVAL" MODEL: the gate DENIES by default. To allow a specific blocked
# command, approve it out-of-band by setting an environment variable when you
# launch pw code (see APPROVAL below), then let the agent retry.
#
# FAIL-CLOSED: if the input can't be parsed into a command, the hook blocks
# rather than allowing an unchecked command through. jq is used when present;
# a sed fallback covers hosts without it.
#
# ASSUMPTION TO VERIFY: the pw code docs say payload fields are snake_case but
# do not document the Bash tool's input schema. This script assumes the same
# shape as other harnesses: .tool_name == "Bash" and .tool_input.command. If every
# Bash call gets blocked with "empty Bash command string", that assumption is
# wrong: launch with PW_HOOK_DEBUG=1 and inspect /tmp/pw-hook-payload.json.
# =============================================================================

set -uo pipefail

# ---- APPROVAL SWITCHES (set when launching pw code) -------------------------
# Either PW_APPROVE_* or the original CLAUDE_APPROVE_* names are accepted, so
# the same habit works with both tools.
#   Approve git writes:            PW_APPROVE_GIT=1    (or CLAUDE_APPROVE_GIT=1)
#   Approve test runs:             PW_APPROVE_TESTS=1  (or CLAUDE_APPROVE_TESTS=1)
#   Approve pw ssh:                PW_APPROVE_SSH=1    (or CLAUDE_APPROVE_SSH=1)
#   Approve protected-dir rm:      PW_APPROVE_RM=1     (or CLAUDE_APPROVE_RM=1)
#   Approve everything (escape):   PW_APPROVE_ALL=1    (or CLAUDE_APPROVE_ALL=1)
APPROVE_GIT="${PW_APPROVE_GIT:-${CLAUDE_APPROVE_GIT:-0}}"
APPROVE_TESTS="${PW_APPROVE_TESTS:-${CLAUDE_APPROVE_TESTS:-0}}"
APPROVE_SSH="${PW_APPROVE_SSH:-${CLAUDE_APPROVE_SSH:-0}}"
APPROVE_RM="${PW_APPROVE_RM:-${CLAUDE_APPROVE_RM:-0}}"
APPROVE_ALL="${PW_APPROVE_ALL:-${CLAUDE_APPROVE_ALL:-0}}"

if [[ "$APPROVE_ALL" == "1" ]]; then
  exit 0
fi

# ---- Read and parse the event JSON from stdin -------------------------------
input="$(cat)"

# Optional: dump the raw payload so you can confirm its field names.
if [[ "${PW_HOOK_DEBUG:-0}" == "1" ]]; then
  printf '%s\n' "$input" > /tmp/pw-hook-payload.json 2>/dev/null || true
fi

extract() { # $1 = jq filter
  printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null
}

if command -v jq >/dev/null 2>&1; then
  tool_name="$(extract '.tool_name')"
  command="$(extract '.tool_input.command')"
else
  # Fallback: extract "tool_name":"..." and "command":"..." with sed.
  tool_name="$(printf '%s' "$input" | sed -n 's/.*"tool_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  command="$(printf '%s' "$input" | sed -n 's/.*"command"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
fi

# Only Bash carries git/test commands. Anything else: no opinion, let it pass.
# (The settings matcher already limits this hook to Bash; this is a backstop.)
if [[ "$tool_name" != "Bash" ]]; then
  exit 0
fi

# If we somehow got no command string, fail closed for Bash specifically.
if [[ -z "$command" ]]; then
  echo "require-approval hook (pw code): empty Bash command string; blocking to fail safe." >&2
  echo "If this happens on every command, relaunch with PW_HOOK_DEBUG=1 and inspect /tmp/pw-hook-payload.json." >&2
  exit 2
fi

# Normalize whitespace for easier matching.
norm="$(printf '%s' "$command" | tr '\n' ' ' | tr -s ' ')"

# ---- Rule 1: git state changes ----------------------------------------------
# Read-only git (status, log, diff, branch, show) is deliberately allowed.
if printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])git([[:space:]]+-[^[:space:]]+)*[[:space:]]+(add|commit|push|merge|rebase|reset|tag|cherry-pick|am|rm|apply|stash[[:space:]]+(push|pop|drop|apply)?)([^[:alnum:]_]|$)'; then
  if [[ "$APPROVE_GIT" == "1" ]]; then
    exit 0
  fi
  {
    echo "BLOCKED (require-approval hook): git state-changing command detected."
    echo "Command: ${norm}"
    echo
    echo "Per the user's standing rule, do NOT run git add/commit/push (or other"
    echo "history-changing git subcommands) without explicit approval. Stop and ask"
    echo "the user to approve. Do not attempt a workaround."
  } >&2
  exit 2
fi

# ---- Rule 2: test runs ------------------------------------------------------
if printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_/])(pytest|py\.test|tox|nox|pw[[:space:]]+workflows[[:space:]]+run)([^[:alnum:]_]|$)' \
   || printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])(npm|yarn|pnpm|bun)[[:space:]]+(run[[:space:]]+)?test([^[:alnum:]_]|$)' \
   || printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])(make|just)[[:space:]]+[^&|;]*test' \
   || printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])(go|cargo)[[:space:]]+test([^[:alnum:]_]|$)' \
   || printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])python[0-9.]*[[:space:]]+-m[[:space:]]+(pytest|unittest)([^[:alnum:]_]|$)'; then
  if [[ "$APPROVE_TESTS" == "1" ]]; then
    exit 0
  fi
  {
    echo "BLOCKED (require-approval hook): test-execution command detected."
    echo "Command: ${norm}"
    echo
    echo "Per the user's standing rule, do NOT run tests without explicit approval."
    echo "Stop and ask the user to approve running this test command."
  } >&2
  exit 2
fi

# ---- Rule 3: pw ssh ----------------------------------------------------------
# Closes the workaround of routing a gated command through a remote shell,
# e.g. `pw ssh aws "cd hello-world; git add ."`.
if printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_])pw([[:space:]]+-[^[:space:]]+)*[[:space:]]+ssh([^[:alnum:]_-]|$)'; then
  if [[ "$APPROVE_SSH" == "1" ]]; then
    exit 0
  fi
  {
    echo "BLOCKED (require-approval hook): 'pw ssh' remote-shell command detected."
    echo "Command: ${norm}"
    echo
    echo "Per the user's standing rule, do NOT run 'pw ssh' (it opens a remote"
    echo "shell on a cluster and can be used to run git-writes or other gated"
    echo "commands out of this hook's sight) without explicit approval. Stop and"
    echo "ask the user to approve. Do not attempt a workaround."
  } >&2
  exit 2
fi

# ---- Rule 4: recursive deletes of PROTECTED CONTAINER directories -----------
# Blocks deleting the CONTAINER itself (rm -rf ~/pw/jobs), not a named child
# underneath it (rm -rf ~/pw/jobs/my-run is fine).
#
# The pw code config dirs are protected so an agent can't remove this hook or
# its settings with a recursive delete.
PROTECTED_DIRS=(
  "$HOME/pw/jobs"
  "$HOME/pw"
  "$HOME/.config/agents/hooks"
  "$HOME/.config/agents"
  "$HOME/.config/pw"
  "$HOME/.config"
  "$HOME"
  "/tmp"
  "/"
)

if printf '%s' "$norm" | grep -qE '(^|[^[:alnum:]_/])rm[[:space:]]+(-[a-zA-Z]*[rR][a-zA-Z]*[[:space:]]+|-[a-zA-Z]+[[:space:]]+-[a-zA-Z]+[[:space:]]+)'; then
  for prot in "${PROTECTED_DIRS[@]}"; do
    # Match the protected path as a COMPLETE argument (optional trailing slash),
    # but not when followed by another path segment (that is a child).
    if printf '%s' "$norm" | grep -qE "(^|[[:space:]])[\"']?${prot}/?[\"']?([[:space:]]|$)"; then
      if [[ "$APPROVE_RM" == "1" ]]; then break; fi
      {
        echo "BLOCKED (require-approval hook): recursive delete of a protected directory."
        echo "Command: ${norm}"
        echo "Protected path: ${prot}"
        echo
        echo "This deletes a SHARED container directory, not just your own artifacts."
        echo "Delete the specific subdirectories you created instead, e.g."
        echo "    rm -rf ${prot}/<the-one-you-made>"
        echo "If you really mean the whole directory, the user approves it with"
        echo "PW_APPROVE_RM=1."
      } >&2
      exit 2
    fi
  done
fi

# ---- Default: no match, no opinion ------------------------------------------
exit 0
