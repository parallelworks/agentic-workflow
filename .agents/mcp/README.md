# `heat` MCP server — run, evaluate and compare tools

`heat_server.py` is a lightweight, **stdlib-only** (Python ≥ 3.9) MCP server with
sixteen tools. Each agent launches its own server process, and the `--tools` flag
decides which tools that process serves: the default (no flag) is `run_heat` and
`poll_heat` for `site-runner-mcp`, exactly as before v0.4.0; `--tools
evaluate_run` serves only `evaluate_run`, for `evaluator-mcp`; `--tools
list_runs,compare_runs,write_summary` serves the three for `compare-agents`; `--tools
list_runs,load_campaign,run_heat,poll_heat,evaluate_run` serves five for
`orchestrator-mcp` (see below for why it also serves its subagents' tools); `--tools
copy_buildcache,run_spack,spack_status` serves three for `site-prep-mcp`; `--tools
launch_ray,ray_status,stop_ray` serves three for `ray-launcher-mcp`; `--tools
new_canvas,render_tiles,render_status,ray_status` serves four for `ray-runner-mcp`. A tool that is not
served is absent from `tools/list` and refused by `tools/call` (`-32602`).

**`run_heat(target, grid, [tol], [max_iter])`** does in code exactly what
`site-runner` does in shell for the run step:
1. Resolve the target via `scripts/_site_query.py`, run as a subprocess with the
   same `python3`.
2. Stage `runs/site-runner-mcp-<target>-<NNNNNN>/`.
3. Run `pw workflows run` against the unmodified `workflows/run.yaml`.

It returns right after the submit step finishes, with the run id and the scheduler
job id. It never waits for the job itself.

For a `scheduler: none` target (no batch system; `run.yaml` runs the job in the
foreground on the login node under the target's `timeout`), `run_heat` first
rejects directives that are not `#` comment lines only and a malformed
`timeout`, adds `timeout` to `run.inputs.json`, and returns as soon as the run's
log shows `SUBMITTED scheduler=none job_id=<host>:<pid>`, while the workflow is
still running the job. `poll_heat` then reports RUNNING until that process
exits, and `evaluate_run` expects exactly 1 host.

**`poll_heat(run_id)`** runs the unmodified `workflows/poll.yaml`, one logged
workflow run per poll named `<run_id>-poll-<N>`, spaced 30 s apart. It reads the
state line from the poll's log and returns as soon as the job has left the queue
(`state: "DONE"`, `done: true`, `left_queue: true`), or after about 7 minutes with
`done: false`, in which case the agent calls it again. `poll.yaml` reports DONE for
any job that is no longer queued, failed ones included, so `poll_heat` (since
v0.3.0) says only "left the queue". Whether the job succeeded is the evaluator's
call.

### Why polling is a tool too
HANDOFF.md originally scoped only the run step. The first real run on `gce-cpu`
(gpt-oss-20b, 2026-10-13) showed that shell polling is the fragile part:
- `pw workflows run` returns as soon as a run is created, so the poll's `{"state":…}`
  line only appears in `pw workflows runs logs <slug>`. The model never saw it.
- Its attempts to recover were blocked (`pw workflows logs`, `sleep 10; …`).
- Three of its calls used malformed tool names (`Bash<|channel|>commentary`).
- It then reported DONE while Slurm still showed the job CONFIGURING.

The repository owner chose to wrap polling as well. As a result `site-runner-mcp`
needs no shell at all.

It is **agent-scoped**: only `site-runner-mcp` sees it, through the inline
`mcpServers` entry in `.agents/agents/site-runner-mcp.md`:

```yaml
mcpServers:
  - heat:
      command: python3
      args: ["-I", ".agents/mcp/heat_server.py"]
      timeout: "10m"   # pw code's default is 30s; clone+build+submit can take longer
```

The tools are exposed to the model as `mcp__heat__run_heat` and `mcp__heat__poll_heat`.

### Long jobs: how polling keeps the session alive
A heat job can sit in the queue and run for hours (grid 1024/2048, or nodes that are
slow to provision). The agent cannot simply wait that long in one call, because two
pw code limits apply:
- **The MCP call timeout.** Each tool call must return within the server entry's
  `timeout` (`"10m"` in the agent definition; pw code's default is 30 s).
- **The stall limit.** pw code ends a subagent that makes no progress for 15 minutes
  (`subagent stopped making progress for 15m0s`, HANDOFF.md Q20).

`poll_heat` is built to stay under both. One call polls every 30 s
(`POLL_INTERVAL_SECONDS`) for at most 420 s (`POLL_BUDGET_SECONDS`, about 7 min),
then returns `done: false`, and the agent's instructions make its next call
`poll_heat` again with the same `run_id`. Each call returns well before the
10-minute timeout, and a new call starts well before 15 quiet minutes have passed,
so the session waits indefinitely in ~7-minute steps without sleeping or idling.
Every poll is still its own logged `poll.yaml` run (`<run_id>-poll-<N>`) and a line in
`polls.jsonl`.

Observed 2026-11-13: a `site-runner-mcp` delegated from the main session by a
foreground Task (azure-cpu, grid 2048, run site-runner-mcp-azure-cpu-000015) stayed
active in `pw code` for 4.1 hours through 34 `poll_heat` calls, and the main session
waiting on it was not cut off. The Q20 cut-off happened with the run agent under
`orchestrator-mcp` (a subagent parent), so the open question is a subagent waiting
on a foreground Task.

**Ceiling: `maxTurns`.** Each `poll_heat` call uses about one agent turn.
`site-runner-mcp` has `maxTurns: 40`, so after `run_heat` and with room for the final
report a session gets roughly 38 polls, about **4.4 hours** of waiting (38 × 7 min).
The limit may not be firm: the 2048 session above recorded 41 turns (34 polls) and
still finished normally, so how pw counts turns against `maxTurns` is unconfirmed
(HANDOFF Q20). Plan on about 34-38 polls per session.
A job that stays queued or running longer ends the session on `maxTurns` before it
leaves the queue; the job itself keeps running, and a new session (or `poll.yaml` by
hand) can pick it up by run id. For longer jobs, raise `maxTurns` in
`.agents/agents/site-runner-mcp.md`, or raise `POLL_BUDGET_SECONDS` (it must stay
safely under the 10-minute timeout, and every change to either is a human decision).
The same pattern, with its own budgets, is used by `ray_status` and `render_status`.

## `evaluate_run` (v0.4.0, for `evaluator-mcp`)

**`evaluate_run(run_id, [l2_tolerance])`** does in code what the `evaluator` does
in shell for one run, for a run id from either run agent:
1. Read `runs/<run_id>/run.inputs.json` and `poll.inputs.json`, take the target
   from the run id, and resolve the target's directives through the protected
   `_site_query.py`. Rejects (nothing staged) an unknown run id, a run with no
   job id, or an unusable `remote_dir`/`cluster`.
2. Claim `runs/evaluator-mcp-<target>-<NNNNNN>/` with an atomic `mkdir` and stage
   the unmodified `poll.yaml`, `fetch.yaml` and `validate.yaml` with their inputs.
3. **Precondition:** one poll (`<eval-id>-poll`). If the job has not left the
   queue, stop with `status: not_ready`, `overall: NOT EVALUATED`; nothing is
   fetched.
4. Fetch (`<eval-id>-fetch`) and validate (`<eval-id>-validate`), reading the JSON
   line from each log. `validate.py` exits non-zero on a failed comparison, so a
   validate workflow that ends `error` but printed a verdict still counts.
5. **Integrity, in code**, against the run's own target: `ranks` vs `mpi_ranks`,
   `mode`, `distinct_hosts` vs the nodes the directives request, convergence
   (`converged` and `iterations < max_iter`), and directives parity (the run's
   `directives_b64` must be the base64 of the target's directives — a byte
   comparison). Each failure is a string in `integrity_flags`.
6. **Always** write `results/<eval-id>/verdict.json` (status, ids, target, grid,
   commit, mpi_ranks, mode, job id, l2_tolerance, directives, workflow slugs,
   record, verdict, integrity_flags, checks, overall, error).

`overall` is PASS only if `verdict.ok` is true and there are no flags.

The node count is read from the directives **for the audit only**, never to launch
anything (AGENTS.md: the run tooling never parses directives). Only exact forms
count: `#SBATCH --nodes=N`, `#SBATCH -N N`, and `#PBS -l …select=N` or `nodes=N`.
Anything else leaves `checks.nodes.ok` null ("not checked"), and the agent is told
to judge it from `directives` and `distinct_hosts`.

Scoped the same way, through `.agents/agents/evaluator-mcp.md`:

```yaml
mcpServers:
  - heat:
      command: python3
      args: ["-I", ".agents/mcp/heat_server.py", "--tools", "evaluate_run"]
      timeout: "10m"
```

## Why hand-rolled
The host has Python 3.9 and no `uv`, and the official MCP Python SDK needs Python
3.10 or newer. A single file with no dependencies ships with the repo and runs
wherever `python3` does.

## Protocol (dual-era)
The protocol was checked against modelcontextprotocol.io on 2026-10-13.
- **Legacy** (2024-11-05 … 2025-11-25): `initialize` (the server echoes the
  client's version if it is listed, otherwise returns 2025-11-25), then
  `notifications/initialized`, then requests.
- **Modern** (2026-07-28): there is no handshake. Each request carries
  `params._meta["io.modelcontextprotocol/protocolVersion"]`. The server answers
  `server/discover`, adds `resultType:"complete"` to modern results, and returns
  `-32022` for unsupported versions.
- Both eras support `ping`, `tools/list`, and `tools/call`.
- Errors:
  - Unknown tool → `-32602`.
  - Unknown method → `-32601`.
  - Bad JSON → `-32700`.
  - Validation and business errors are returned as `isError: true` with a
    structured result.
- Framing is newline-delimited UTF-8 JSON-RPC. stdout carries MCP messages only,
  and the server exits when stdin closes.

## Why it lives under `.agents/`
The server runs as the user and its `_pw()` allowlist is the safety boundary, so
agents must not be able to rewrite it. pw code makes any change under
`<workspace>/.agents/` ask a human first, whether by file tool or shell, in every
mode except `bypass-permissions`; in `-p` runs such a write simply fails. The same
reasoning puts the digest hook in `.agents/hooks/`. Hook trust covers only the
hook command, not the script it runs.

- **`_site_query.py`:** the server executes only `.agents/mcp/_site_query.py`, a
  path fixed relative to the server file.
- **Parity check:** before each target lookup, it checks that this copy is
  byte-identical to `scripts/_site_query.py`, the copy `site-runner` runs. If they
  differ, `run_heat` is rejected and nothing is staged.
  - This catches tampering with the unprotected copy, and keeps target resolution
    identical for both run agents.
  - After a legitimate change to `scripts/_site_query.py`, a human must re-copy
    it: `cp scripts/_site_query.py .agents/mcp/`.
- **`python3 -I`:** both the server and the hook run in isolated mode, which
  ignores `PYTHON*` environment variables and personal site-packages. PyYAML comes
  from system site-packages, so parsing is unchanged.

## Guarantees enforced in code
- **Platform access:** the only platform access is `_pw()`. Its allowlist is
  `pw workflows run` (the submission) plus read-only `pw workflows runs view|logs`,
  used to read the outcome. No `pw ssh`, no scp, no environment dumps, no secret
  files.
- **`grid >= mpi_ranks`:** a smaller grid would make every rank `MPI_Abort`. Such a
  call is rejected before anything is staged or submitted. This is an intentional
  difference from the shell path.
- **Directives:** passed verbatim, base64-encoded. The bytes are identical to
  `_site_query.py … directives | base64 -w0`.
- **Tool scoping:** a process serves only the tools named by `--tools`; calls to
  any other tool are refused.
- **Comparison only reads:** `list_runs`, `compare_runs` and `write_summary` read
  local files (and `_site_query.py`); the only things they write are a new report
  directory with its `comparison.json` and `report.md`, and that report's summary.
- **Campaign loading only reads:** `load_campaign` reads one file directly inside
  `campaigns/` (no other path is accepted) and target fields through the protected
  `_site_query.py`; it writes nothing and refuses a campaign of more than
  `MAX_CAMPAIGN_RUNS` (21) runs.
- **Evaluation never resubmits:** `evaluate_run` runs only poll, fetch and
  validate against the run agent's existing remote dir.

## Artifacts
| Path | Contents |
|------|----------|
| `runs/<id>/run.yaml`, `run.inputs.json` | Same layout as the shell path |
| `runs/<id>/poll.yaml`, `poll.inputs.json` | Poll staged and pre-filled (cluster, scheduler, job_id) |
| `runs/<id>/submit.json` | Exact `pw` argv, workflow slug, job id, timestamps, status |
| `runs/<id>/rpc.jsonl` | This run's tools/call requests and responses |
| `runs/<id>/polls.jsonl` | One line per poll: N, workflow slug, state, raw scheduler state |
| `runs/<id>/agent-digest.json` | Redacted summary of the agent's session (tokens, turns, tool calls), written by `.agents/hooks/agent_digest.py` from a pw code hook |
| `runs/evaluator-mcp-<t>-<N>/` | Staged poll/fetch/validate yaml + inputs, `rpc.jsonl`, `agent-digest.json` |
| `results/evaluator-mcp-<t>-<N>/verdict.json` | The evaluation (always written, whatever the outcome) |
| `runs/_mcp/heat-<UTC>-<pid>.jsonl` | Every JSON-RPC message in or out for one server process, including the handshake. Also mirrored to stderr |

The trace files use `.jsonl` rather than `.log`. They hold only JSON-RPC messages
and the tool's structured result, never the environment or raw platform output, so
agents such as `compare-agents` may read them.

## Debugging without MCP
```
python3 -I .agents/mcp/heat_server.py --stage-only <target> <grid>   # stage only, no submit
python3 -I .agents/mcp/heat_server.py --evaluate <run_id>            # one evaluate_run; DOES run poll/fetch/validate
python3 -I .agents/mcp/heat_server.py --list [target]                # list_runs
python3 -I .agents/mcp/heat_server.py --compare <mcp_run> <shell_run> # compare_runs; claims a report dir
```

## Using it with pw code
1. Approve Workspace Trust at an interactive `pw code` launch in this repo.
   Agent definitions and their servers are ignored until you approve, and `-p`
   runs skip unapproved config silently. Any change to an agent file asks again.
2. Pre-approve the tools, or `-p` runs auto-deny them:
   `--allowedTools mcp__heat__run_heat --allowedTools mcp__heat__poll_heat`
   (site-runner-mcp) or `--allowedTools mcp__heat__evaluate_run` (evaluator-mcp),
   or add them with `/permissions add`.
3. Enable the session-summary hooks once with `/hooks trust`.
4. Check: `/mcp` under `pw code --agent site-runner-mcp` lists `heat`; the main
   session's `/mcp` does not. Likewise under `--agent evaluator-mcp`, which lists
   only `evaluate_run`.

## Diagnosing a failed run
| Symptom | Cause | Where to look |
|---------|-------|---------------|
| No handshake in the trace | Protocol | `runs/_mcp/*.jsonl` |
| `isError` / `failed` result | Tool logic | The returned result and `submit.json` |
| No tools/call at all | Prompting or description | The pw code session |

## Conformance against pw code
**Source:** the server trace from the error-path gate on 2026-10-13. CLI `pw` v7.122.0;
the client identified itself as `pw-code` 1.0.0. Model `gpt-oss-20b`. Command:
`pw code -p "... bigcluster-cpu with grid 16" --agent site-runner-mcp --allowedTools mcp__heat__run_heat`.

**Observed sequence:** `server/discover` → `tools/list` → `prompts/list` → `tools/call`.
pw code sent no `initialize` and no notifications.

| Check | Observed | Spec (2026-07-28) | Verdict |
|-------|----------|-------------------|---------|
| Era | Modern 2026-07-28 only | — | pw code is a modern client |
| Probe | `server/discover` first | Optional, RECOMMENDED on stdio | Conforms |
| `_meta` on every request | `protocolVersion`, `clientInfo`, and `clientCapabilities` (`{roots:{listChanged:true}}`) on all four requests | MUST | Conforms |
| `initialize` / `initialized` | Never sent | Not part of the modern era | Conforms; the server's legacy branch is untested by pw code |
| `prompts/list` | Sent, although discover advertised only `tools` | Clients are expected to use only advertised capabilities | **Divergence (minor).** The server's `-32601` is the correct reply, and pw code tolerated it silently. No accommodation was needed |
| `tools/call` | `{name, arguments:{grid:16 (integer), target}, _meta}` | Matches CallToolRequest | Conforms |
| Result handling | Accepted `resultType`, `structuredContent`, and `isError:true`; the model got the error text | Clients SHOULD pass tool errors to the model | Conforms |

**Accommodations of pw code quirks in the server code:** none so far.

**Not exercised by pw code:** `ping`, `notifications/cancelled`, timeouts, and
version-mismatch retry.

**Re-check with v0.2.0 (2026-10-14).** Same model and client. The trace sequence is
unchanged (`server/discover` → `tools/list` → `prompts/list` (-32601) → `tools/call`).
- **Error gate (`gce-cpu`, grid 2 < 4 ranks):** rejected in 2 iterations, 11,295
  tokens, nothing staged.
- **Happy path (`gce-cpu`, grid 128):** run `site-runner-mcp-gce-cpu-000002`, Slurm
  job 4. Five polls in one `poll_heat` call: four returned PENDING (CONFIGURING),
  while the nodes warmed up, and the fifth returned DONE. sacct reports COMPLETED
  0:0 on 2 nodes. The model's DONE was truthful.
  - It took 3 iterations, 18,095 tokens, and 2 tool calls with 0 failures.
  - The v0.1 run with Bash polling took 10 iterations, 71,901 tokens, and 9 calls
    with 5 failures, and reported a false DONE.

**Findings outside this server (pw v7.122, gpt-oss-20b only model available):**
- **Hooks in `-p` runs:** `SessionEnd` never fired. `SubagentStop` was later
  confirmed to fire in `-p` for a delegated agent (gpt-oss-120b, 2026-10-14); in the
  20b sessions no delegation ever succeeded, so it had no chance to. This was
  observed although
  `/hooks trust` was recorded for the workspace. An interactive session with the same
  config did fire `SessionEnd` (payload keys `cwd, hook_event_name, permission_mode,
  reason, session_id, transcript_path`), so hooks appear to be off in `-p` mode.
  Back the digest up manually (see AGENTS.md); `runs/_mcp/hooks.jsonl` shows whether
  a hook ever fired.
- **Default routing:** a generic "Run the heat job on target gce-cpu…" with no
  `--agent` picked `subagent_type: "site-runner-mcp"`, which is the correct routing
  decision. The delegation itself failed: every one of the 7 attempts named the tool
  `Task<|channel|>commentary`, a gpt-oss harmony channel tag that pw code does not
  strip.
  - The model then claimed it was submitting. Nothing was submitted.
  - The session took 24 iterations and 491k tokens.
  - Until that is fixed, pass `--agent site-runner-mcp` explicitly.

**Run after moving the server to `.agents/mcp/` (2026-10-14, gpt-oss-20b, `-p`).**

| Agent | Iterations / tokens | Result |
|---|---|---|
| `site-runner-mcp`, grid 2 | 2 / 13k | Rejected cleanly |
| `site-runner-mcp`, grid 128 (run 000003) | 3 / 19.8k | Slurm job 5 COMPLETED. 6 polls, true DONE |
| `site-runner`, attempts 3–4 | 23 / 415k; 53 / 1.12M | See below |
| `evaluator` on both runs | 37 / 434k | Staged into the run agents' dirs, ran no workflow, nothing validated |
| `compare-agents` | 15 / 120k | Empty answer, nothing written |

- **`site-runner` attempt 3** stopped after staging, with empty directives and an
  invented `tol`/`max_iter`.
- **`site-runner` attempt 4** submitted job 6 as `site-runner-gce-cpu-000001`. That
  id reused attempt 3's directory: `GlobSearch` did not list directories.
  - It polled once, then ended without DONE. Job 6 FAILED (exit 2, `converged:false`).
  - The cause was its invented `tol` 1e-6 and `max_iter` 20000.
  - Its `directives_b64` lacks the final newline.
  - 20 of its 52 calls failed.
- **Common failure:** the dominant one in every shell-capable agent is gpt-oss's
  malformed tool names (`X<|channel|>commentary`). `site-runner-mcp`, with two
  typed tools, was not affected in these runs.

**Same tests on gpt-oss-120b (2026-10-14).** Separate vLLM provider, same
`--tool-call-parser openai`. Zero malformed tool names in all 8 sessions.

| Agent | Iterations / tokens | Result |
|---|---|---|
| `site-runner-mcp`, grid 2 | 2 / 13k | Rejected cleanly |
| `site-runner-mcp`, grid 128 (run 000004) | 3 / 20k | Job 9 COMPLETED; evaluator pass, relative L2 0 |
| Main session, no `--agent`, grid 2 | 4 / 91k | One clean `Task` to `site-runner-mcp`. Routing works; on 20b all 7 attempts were malformed |
| `site-runner`, attempt 1 | 12 / 135k | Retyped the directives by hand. Gave up after 3 denials |
| `site-runner`, attempt 2 (run 000002) | 31 / 396k | Submitted job 10, polled with `sleep` gaps, reported DONE. Job FAILED (see below) |
| `evaluator`, attempt 1 | 9 / 77k | Gave up after one denial (`pw compute-clusters list`) |
| `evaluator`, attempt 2 | 34 / 486k | Ran all four fetch/validate workflows with correct verdicts. Saved no `verdict.json` |
| `compare-agents` | 15 / 156k | Wrote report and JSON; tokens and turns match the digests |

- **Run 000002 (`site-runner`, attempt 2):** it copied `tol` 1e-6 and `max_iter`
  20000 from the earlier 20b run's `run.inputs.json`. Job 10 therefore FAILED
  (exit 2, not converged).
  - It never ran `_site_query.py`. The model encoded the directives itself,
    correctly apart from the final newline.
- **`compare-agents` report:**
  - It calls the directives "different", but they differ only by the final newline.
  - It omits the guard note.
  - It made no platform cross-check.
- **DONE does not mean success.** `poll.yaml` reports `DONE` for any job that has
  left the queue, including FAILED ones (job 10). Both run agents' DONE therefore
  means finished, not succeeded. The evaluator is what catches a failure.

**Clean-slate pair on gpt-oss-120b (2026-10-14, `poll_heat` v0.3.0).** The stale
`site-runner` runs were removed first, and the allow list gained the
`run.inputs.json`/`poll.inputs.json` template rules (see AGENTS.md).

| Agent | Iterations / tokens | Result |
|---|---|---|
| `site-runner`, without the inputs-template rules | 22 / 290k | Job 11 FAILED on 1 node (see below) |
| `site-runner` (run 000001) | 46 / 884k | Job 12 COMPLETED, converged in 22161 iterations. Ended while its last poll still read PENDING |
| `site-runner-mcp` (run 000005) | 3 / 20.5k | Job 13 COMPLETED. Reported "the job has left the queue" |
| `evaluator` on both runs | 29 / 335k | Both pass, relative L2 0. Still no `verdict.json` saved |
| `compare-agents` | 8 / 84k | Correct figures. Wrongly says the shell run's final poll reached DONE |

- **Job 11:** the model hand-computed base64 that decoded to garbled `#SARB_` lines,
  which Slurm ignored, so the job ran on 1 node. It also invented `tol` 1e-6 and
  `max_iter` 10000; 1e-6 is `validate.yaml`'s tolerance. The job FAILED.
- **Run 000001 parity:** only `remote_dir` differs from the MCP run, plus
  `mpi_ranks` as a number instead of a string. The directives are byte-identical.
  - It worked the directives through a `WriteFile` + `base64` file, which it
    left in the repo root, not through `_site_query.py`.
- **Tool names:** zero malformed names in all 5 sessions.

**Session record:** `~/.local/state/pw/code-sessions/<session>.jsonl` holds the
messages, tool calls by name, and per-request token `usage`. It has no MCP
protocol-level detail; for that, use the server trace.

## `evaluate_run` checks without pw code (2026-10-15, v0.4.0)

Run through `--evaluate <run_id>` and over stdio, before any agent used it. The
cloud nodes had no capacity, but poll, fetch and validate run on the login node,
so these are live workflow runs. The outputs were moved out of `runs/` and
`results/` afterwards, so the agent's first evaluation is `evaluator-mcp-…-000001`.

| Run | Expected | Result |
|---|---|---|
| `site-runner-mcp-gce-cpu-000003` (job 5) | PASS | evaluated, PASS, no flags |
| `site-runner-mcp-gce-cpu-000007` (job 16) | PASS | evaluated, PASS, no flags |
| `site-runner-gce-cpu-000001` (job 12) | PASS | evaluated, PASS, no flags |
| `site-runner-gce-cpu-000000` (job 17, garbled directives) | FAIL | evaluated, FAIL: RANKS_MISMATCH (1 vs 4), MULTI_NODE_MISMATCH (1 vs 2), DIRECTIVES_MISMATCH |
| `site-runner-mcp-gce-cpu-000006` (job 15, FAILED on the cluster) | FAIL | failed: fetch found no solver JSON record |
| `site-runner-mcp-gce-cpu-000008` (job 18, cancelled) | FAIL | failed: "no solver JSON record found on cluster" |
| throwaway run pointing at a RUNNING job | not ready | not_ready, NOT EVALUATED; nothing fetched |
| unknown run id / `l2_tolerance: "abc"` | rejected | rejected, nothing staged |
| `run_heat` on a `--tools evaluate_run` server, and `evaluate_run` on a default server | refused | `-32602 Unknown tool` both ways |

## `list_runs` and `compare_runs` (v0.5.0, for `compare-agents`)

Added because `compare-agents` twice paired the wrong evaluator verdicts by hand
(2026-10-15, gpt-oss-120b): with six `evaluator` verdicts for three runs it read
some, never opened the newest, and reported that the shell evaluator passed a run
whose newest verdict failed it. The pairing is now code; the model writes the
report.

- **`list_runs([target])`** lists each run (`site-runner-mcp-…`, `site-runner-…`)
  with grid, commit, job id, poll count (MCP: `polls.jsonl`; shell: `poll.yaml`
  invocations in its hook digest) and the evaluator ids that evaluated it.
- **`compare_runs(mcp_run_id, shell_run_id)`** returns, for one pair of runs of
  one target:
  - Input parity: differences other than `remote_dir`, with value-equal type
    differences such as `4` vs `"4"` listed separately.
  - `comparable`: same commit and grid.
  - Whether each run's `directives_b64` matches the target.
  - Poll counts and session cost per run.
  - For each run, each evaluator's NEWEST verdict, with older ones listed as
    `superseded`, `record_equal`, `verdict_equal`, `flags_only_mcp`,
    `flags_only_shell` and `overall_agree`. The `evaluator`'s file has no
    `overall`, so the same rule is applied to it: PASS only if `verdict.ok` and
    no flags. A verdict written before integrity checks existed is `UNKNOWN`.
  - Session cost counted once per `session_id`, with `tokens_per_id` for an
    evaluator session that evaluated several runs.
  
  It claims `results/compare-agents-<target>-<NNNNNN>/` with an atomic `mkdir`
  and saves `comparison.json` there, so a report can no longer overwrite an
  earlier one. Since v0.6.0 it also writes `report.md`: every table, with each
  figure's source, rendered from `comparison.json`.
- **`write_summary(report_dir, summary)`** (v0.6.0) replaces the placeholder at
  the end of that `report.md` with the model's summary (markdown, at most 4000
  characters). It works once per report, only on a `compare-agents-…` directory,
  and never touches the tables. Added after the first tool-based run, in which
  the model rewrote the tables by hand and mislabeled the flag columns, called a
  comparable pair "not comparable", and repeated session totals as per-run costs.

CLI checks (2026-10-15), on `site-runner-mcp-gce-cpu-000007` vs `site-runner-gce-cpu-000000`:
- **Parity and cost:**
  - Parity fails on `directives_b64` only, with the same commit.
  - Only the shell run's directives do not match the target.
  - Costs: 20,276 tokens / 3 turns (MCP) vs 673,862 / 41 (shell).
- **Evaluator pairs:**
  - Both evaluators PASS the MCP run, with equal records and verdicts.
  - Both FAIL the shell run. Only evaluator-mcp raised DIRECTIVES_MISMATCH.
  - Per evaluated run: `evaluator` 222,480 tokens, `evaluator-mcp` 11,869.
- **Superseded verdict:** with a superseded verdict put back temporarily, the
  newest (`-000008`) was used and `-000006` was listed as superseded.
- **Swapped arguments:** rejected, and no directory was claimed.

## Directives comparison ignores trailing whitespace (v0.6.1)

`site-runner-gce-cpu-000003` (job 28) encoded its directives without the final
newline. `run.yaml` writes a newline after the block (`echo ""`), so the job
script Slurm received was line-for-line the target's directives. Even so, v0.6.0's
byte comparison flagged the run `DIRECTIVES_MISMATCH` in `evaluate_run` and as a
parity failure in `compare_runs`. Both now decode the base64 and compare the text
with trailing whitespace stripped. `evaluate_run` notes the case in
`checks.directives.note`, and `compare_runs` lists it under
`whitespace_only_differences`. A genuinely different block, such as the garbled
`site-runner-gce-cpu-000000`, is still flagged.

## `load_campaign` (v0.8.0, for `orchestrator-mcp`)
`orchestrator-mcp` calls only `Task`, `mcp__heat__load_campaign` and
`mcp__heat__list_runs` (the unchanged compare-agents tool, reused to check that
every run id a run agent reports exists). It delegates only to `site-runner-mcp`
and `evaluator-mcp`, so a campaign never needs a shell or a file tool.

**Its server also serves `run_heat`, `poll_heat` and `evaluate_run`.** Observed on
pw v7.131 (2026-11-04, gpt-oss-20b):
- A custom agent's `tools:` list is a RESTRICTED SET for every subagent it starts,
  at any depth. A subagent whose tools are all outside it is refused
  (`subagent_type "site-runner" is unusable from this agent: its tools (ReadFile,
  WriteFile, Bash) are all outside this agent's restricted set (...)`).
- The check is against tools the session actually HAS, not names in `tools:`.
  With the server serving only `list_runs,load_campaign`, Task failed with `agent
  type "site-runner-mcp" tools (mcp__heat__run_heat, mcp__heat__poll_heat) match
  no tools available in this session`.
- Subagents use the PARENT's MCP server process; they do not start the one in
  their own definition. So the orchestrator's server must serve its subagents'
  tools, and it cannot refuse them to the orchestrator alone. Only the prompt and
  the server's instructions (which, when `load_campaign` is served, say never to
  call the run tools directly) keep the orchestrator from calling them.
- A `default` subagent started from it, and the default subagents THAT one
  started, got `unknown tool "ReadFile"` / `unknown tool "Bash"` on every call: the
  restriction is inherited, not merely an approval prompt.

**`load_campaign([campaign])`** reads `campaigns/<campaign>` (`grid-sweep`,
`grid-sweep.yaml` and `campaigns/grid-sweep.yaml` are all accepted; anything
outside `campaigns/` is rejected) and returns:
- `solver`: `tol` and `max_iter` (the run_heat defaults, listed in
  `defaults_used`, when the campaign omits them);
- `grids` and `targets`, each target checked against `sites/sites.yaml` with its
  `mode`, `scheduler` and `mpi_ranks`;
- `runs`: the target x grid list to dispatch, one `site-runner-mcp` task each;
- `skipped`: unknown targets, and grids smaller than a target's `mpi_ranks`
  (which `run_heat` would reject), each with a reason.

With no `campaign` it lists the campaign files. A campaign that expands to more
than `MAX_CAMPAIGN_RUNS` (21) runs is rejected, so one call cannot fan out an
unbounded number of cluster jobs. The file is parsed with PyYAML from system
site-packages when available, else with a minimal parser for the documented
campaign shape. Debug without MCP: `python3 -I .agents/mcp/heat_server.py
--campaign [file]`.

Note that `campaigns/grid-sweep.yaml` names `pbs-*`/`slurm-*` targets that are
not in the current `sites/sites.yaml`, so every entry comes back in `skipped`.

## `copy_buildcache`, `run_spack`, `spack_status` (v0.9.0, for `site-prep-mcp`)
Site preparation, outside the campaign flow. Ids are
`site-prep-mcp-<target>-<NNNNNN>`, one per tool call that starts a workflow,
staged under `runs/<id>/` with the workflow, its inputs and a record.

**`copy_buildcache(target, uri)`** stages `workflows/buildcache.yaml` and waits
(up to 9 min) for it. On the cluster the workflow runs `pw buckets cp <uri>
<basename>` in `$HOME`, refuses an archive with absolute or `..` members, and runs
`tar -xzf <basename>`; it prints one `{"status":"copied",...}` line with the
archive's size and top-level directories. The uri must match
`pw://<user>/<bucket>/[<dir>/...]<name>.tar.gz` (letters, digits, `. _ -`; no `.`
or `..` segments); anything else, `.tag.gz` included, is rejected before
anything is staged. The check is repeated in the workflow. Record: `prep.json`.
The copy runs with the cluster's own `pw` CLI, so the workflow declares
`permissions: ['*']`; the server itself still only runs `pw workflows run|runs`.
An archive made the way spack-builder's README describes (`tar -czf ... -C
$(dirname $buildcache_path) $(basename $buildcache_path)`) unpacks to
`~/spack-buildcache`, spack-builder's default `buildcache_path`.

**`run_spack(target)`** stages `workflows/spack.yaml`, a wrapper whose one step
`uses: github/parallelworks/workflows@canary` with `$yaml:
workflows/spack-builder/yamls/general.yaml` (spack-builder is called, not copied).
Inputs come from the target:
- `scheduler: none` → `scheduler: false` (inspect and build on the login node);
- slurm → the `#SBATCH --partition`/`-p` and `--time`/`-t` lines become
  spack-builder's `partition` and inspection `time`, and the other lines go to
  `slurm.scheduler_directives` verbatim;
- pbs → all lines go to `pbs.scheduler_directives`;
- `build_gpu` is true for a gpu-mode target.
Every other spack-builder input keeps its default (`~/spack`,
`~/spack-buildcache`, `~/pw/software/modules`, build on the login node). It
waits 20 s to catch a run that fails at once, writes `submit.json` and returns
`started`. spack-builder checks out its own `app/` from branch `canary`, so the
build scripts follow canary whatever ref the wrapper pins. Debug the mapping
without running anything: `python3 -I .agents/mcp/heat_server.py --spack-inputs
<target>`.

**`spack_status(run_id)`** is read-only (`pw workflows runs view`, plus
`runs logs --failed` on a failure). It checks every 30 s for up to 7 min,
returning early when the run ends, with `state`, `jobs`, `done` and
`succeeded`, and appends each check to `statuses.jsonl`. A run id from any other
tool is rejected. On success spack-builder leaves a placeholder endpoint
`spack-builder-<run slug>` running; the server cannot remove it (`pw endpoints
delete` is allowlisted only for `ray-cluster-*` names, see v0.10.0), so a human
deletes it.

Untested against a cluster as of 2026-11-10; in particular, that the subworkflow
fills spack-builder inputs the wrapper does not pass with their defaults.

## Ray fleet tools (v0.10.0, for `ray-launcher-mcp` and `ray-runner-mcp`)
These tools are outside the campaign flow. They run one long-lived Ray cluster that
spans every cpu target, and the bag-of-tasks app `app/fractal/` (see its README)
pushes tiles into it. Ids are
`ray-launcher-mcp-fleet-<NNNNNN>` and `ray-runner-mcp-fleet-<NNNNNN>`. They take
`fleet` instead of a target because the cluster spans every target. Each id is
staged under `runs/<id>/` like the other tools' ids.

`_pw()` now also allows read-only `pw endpoints list` and `pw endpoints delete
<name>`, but only when the name matches `ray-cluster-*`. `stop_ray` is the only
caller of the delete.

**`launch_ray([walltime], [ray_version], [targets])`** stages `workflows/ray.yaml`. It is a
byte-for-byte local copy of ray-cluster's `workflows/ray-cluster/yamls/general.yaml`
(`parallelworks/workflows`; commit in its header), run as the TOP-LEVEL workflow.
Calling it as a subworkflow fails: its app/ checkout lands in the subworkflow's
directory while its start script looks in the top-level run directory (run
workable-ringtail, 2026-11-13; see HANDOFF.md, "Workflow Writing/Design Feedback").
Its inputs (built by `ray_inputs`):
- `head.resource: workspace`;
- `workers`: one row per cpu target, built by `ray_worker_row` (identical rows once).
  With `targets` (a list of names, or a comma-separated string), only those targets,
  in that order (repeats dropped). An unknown name, a gpu target or an empty list
  rejects the launch before anything is staged, and `cluster.json` records
  `targets_requested`;
- `ray_settings`: `name: ray-cluster` (the endpoint is `ray-cluster-<slug>`) and
  `ray_version`, default 2.40.0;
- `workload_settings`: `workload_type: cluster_only`, `run_user_script: false`.

How a target becomes a worker row:
- **slurm**: `--partition`/`-p`, `--time`/`-t` and `--nodes`/`-N` become the row's
  fields. `--ntasks-per-node` × `--cpus-per-task` becomes one
  `--cpus-per-task=<cores per node>` line, because ray-cluster runs ONE worker task
  per node. That keeps the target's cores per node.
- Lines ray-cluster's worker job writes itself are left out: `--ntasks`/`-n`,
  `--job-name`/`-J`, `--output`, `--error`, `--export`. Everything else goes to
  `scheduler_directives` verbatim.
- **pbs**: `-q`, `-l walltime=` and `-l select=` become fields. `:mpiprocs=K` is
  dropped from the select string: it lists a node K times, while ray-cluster starts
  one worker per node index. `-N`, `-j`, `-o`, `-e` and `-V` are left out; other
  lines pass verbatim.
- **scheduler none**: `scheduler: false`, an SSH worker on the login node.
- `walltime` overrides the time of every slurm/pbs row. gpu targets are skipped.
  `sites.yaml` is never edited.

Debug the mapping without running anything:
`python3 -I .agents/mcp/heat_server.py --ray-inputs [walltime] [target,target,...]`.

`launch_ray` refuses while any `ray-cluster-*` endpoint is listed, because a new head
stops any other Ray on its host. It records the endpoints listed before the launch.
It then checks every 15 s, for up to 9 min, for the workflow to complete and its
endpoint to be listed. The endpoint is found as `ray-cluster-<slug>`; failing that,
as the one new `ray-cluster-*` endpoint; failing that, as the name in the run's log.
The result is `ready`, `starting`, `rejected` or `failed`. State goes to
`cluster.json` and the rows to `workers.json`.

**`ray_status([run_id])`** is read-only and refreshes `cluster.json`:
- `ready`: the workflow completed and the endpoint is listed.
- `starting`: the workflow is still running. While starting, it re-checks for up to
  7 min.
- `failed`: the workflow ended in error.
- `stopped`: the endpoint is gone.

With no run id it checks the newest launcher id.

**`stop_ray(run_id)`** runs `pw endpoints delete ray-cluster-<slug>` and waits up to
3 min for the endpoint to leave the list. It is safe to call again; an endpoint that
is already gone returns `stopped`. ray-cluster's teardown then cancels the worker
jobs and stops Ray.

**`new_canvas(tiles, [tile_px], [max_iter], [palette], [cluster_run_id])`** needs a
`ready` cluster. It stages `workflows/fractal.yaml` with `action: init` and waits up
to 5 min. On the workspace the workflow:
1. sparse-clones `app/fractal` at the commit;
2. finds the cluster's job dir by its `ENDPOINT_NAME`;
3. runs `render.py init` with the cluster's venv.

The canvas id is this call's run id, and the record is `canvas.json`.

**`render_tiles(canvas_id, count|all|rect, [order])`** stages `action: add`.
- The workflow `ray job submit`s `render.py add` to the head (Ray Jobs, port 8265),
  then follows `ray job logs` until the job ends. Cancelling the workflow runs
  `ray job stop`.
- The tool returns `submitted` once the log shows `SUBMITTED ray_job=` (at most 2
  min). If the render already finished by then, it returns its result
  (`added`/`partial`/`failed`). The record is `submit.json`.

**`render_status(run_id)`** is read-only on the platform side.
- For a render id it checks every 20 s for up to 7 min. It returns the driver's
  final JSON line (`rendered`, `failed`, `tiles_per_s`, `nodes`, `cores`,
  `per_site`, `canvas`) and the latest `k/n tiles` progress line, and appends to
  `statuses.jsonl`.
- For a canvas id it runs `action: status` as `<canvas-id>-status-<n>`, staged in
  the canvas's own dir.

Tested offline on 2026-11-13. A fake `pw` exercised every success and rejection path
of the six tools. `render.py` ran as a Ray Job on a local Ray cluster shaped like
ray-cluster's (head `--num-cpus=0`, two `--num-cpus=1` nodes) against the upstream
dashboard:
- incremental adds;
- two concurrent submissions with no duplicate tile;
- a canvas checksum equal to the local reference;
- `redraw` after a dashboard reset.

Not yet run on the platform. The spike in HANDOFF.md lists what to confirm first.

## Workshop Studio tools (v0.11.0, for `studio-launcher-mcp`)
These tools are outside the campaign flow. They launch the locked-down workshop
configuration of [ACTIVATE Studio](https://github.com/parallelworks/activate-studio)
(`workflows/studio.yaml`, `workflows/studio.inputs.json`; see
`workflows/studio.readme.md`). Ids are `studio-launcher-mcp-<cluster>-<NNNNNN>`,
staged under `runs/<id>/` like the other tools' ids. `<cluster>` is the sites.yaml
target name, or else the cluster name.

`_pw()` now also allows three read-only verbs. Each prints a name or a list, never a
credential:
- `pw auth identify-platform`, for the platform host;
- `pw auth whoami`, to turn a bare cluster name into `pw://<user>/<cluster>`;
- `pw cluster list -o json`, to check that the cluster exists and is active.

**`launch_studio(target, studio_root)`** runs these steps, in order:
1. **Studio root check.** This runs first, so a refused root never reaches `pw`.
   - A root in a home directory is refused with a `WARNING:` error that gives the
     reasons from the readme: `~...`, `$HOME`/`$USER`, a relative path (it resolves
     under home), `/home*`, `/homes`, `/root`, `/Users`, `/users`, `/u`, `/nethome`,
     `/export/home`, `/var/home`, `/usr/home`, or this host's own home.
   - The root must also be absolute, use only `[A-Za-z0-9._/-]`, have no `.`/`..`
     component and not be `/`. `studio.yaml` passes `workdir` through
     `eval "echo ..."` on the cluster, so the charset is a shell-injection guard as
     well.
2. **Template check.** `studio.inputs.json` must still be the locked-down
   configuration, or the launch is refused:
   - `posture: multi-strict` and `session_method: web`;
   - `custom_tools: false`, `shared_chat_history: false` and `admins: ""`;
   - empty `pw_api_key` and `oidc_client_secret`;
   - the three paths under `/shared`.
3. **Resource.** A `pw://<user>/<cluster>` URI is used as given. A sites.yaml target
   name gives its `ssh_name`. Any other name becomes `pw://<whoami>/<name>`. A
   cluster of the signed-in user must be listed and `active`. Another user's
   (shared) cluster cannot be listed and is passed through.
4. **Platform host.** `pw auth identify-platform` follows the same order as every
   other `pw` call: `--platform-host`, `PW_PLATFORM_HOST`, `PW_CONTEXT`, then the
   current context. So the host is the one the pw code session runs against.
   Scheme and trailing slash are stripped.
5. **Inputs.** Every string in the template equal to `/shared`, or starting with
   `/shared/`, gets `studio_root` in place of `/shared`. With `/mnt/ws`, the workdir
   becomes `/mnt/ws/studio-admin/studio-work`. Each final path is checked again.
   `studio.yaml` is copied unmodified. Its own `/shared` logic only fills in
   *empty* path inputs, which the template never has.
6. **Launch.** It runs `pw workflows run --name <id>` and waits up to 9 min. A
   launch also succeeds when the session's endpoint (`studio-workshop`) is already
   listed: that is the readme's "Restart". A warning in the result says so.

States:
- `ready`: the workflow completed and the endpoint is listed, matched by name or by
  the URL `expose_session` prints after `URL from endpoint.log:`.
- `unconfirmed`: the workflow completed but no endpoint is listed. The result
  includes the log after that marker.
- `starting` and `failed`.

The state is recorded in `studio.json`.

**`studio_status([run_id])`** is read-only. It refreshes `studio.json` and re-checks
every 20 s for up to 7 min while the workflow is running. With no run id it checks
the newest launch.

There is no stop tool. Stopping is the readme's Cleanup run
(`session_method: cleanup`), which a human runs.

Debug the inputs without launching (runs only the read-only queries):
`python3 -I .agents/mcp/heat_server.py --studio-inputs <target> <studio_root>`.

Tested on 2026-12-15:
- `--studio-inputs` against the live CLI. It resolved `labgpu` and a `pw://` URI,
  read the host `activate.parallel.works`, and refused an `off` cluster, an unknown
  cluster and a `/home` root.
- The MCP path, under a fake `pw`: `tools/list`, a `~/studio` rejection with no
  `pw` call, and a `ready` launch whose staged `studio.yaml` is byte-identical.

Not yet launched on a real cluster.
