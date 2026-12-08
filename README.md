# hportalc

A guarded doorway between a local AI coding agent (with ready-made hooks for
Claude Code and Antigravity; the HPC side is agent-agnostic) and a PBS-managed HPC.

It lets the agent **upload job scripts, submit them, monitor them and read their
logs**, while making it hard to:

- **delete or damage data** by accident, and
- **use the login node for computation**: all real work has to run inside PBS jobs.

> **Status:** design and scripts only. The scripts pass the local mock tests in
> `tests/`, but nothing here has been run against a real HPC yet. Check your
> HPC's acceptable-use policy before deploying (see `docs/rollout-plan.md`).

## How it works

```
 Local PC (WSL)                                        HPC login node
 ┌──────────────────────────────┐                     ┌──────────────────────────────────────┐
 │ Claude Code / Antigravity    │                     │ sshd                                 │
 │  ├─ permission rules         │   ssh hportalc …    │  └─ authorized_keys: this key may    │
 │  │   (settings.json / hook)  │ ──────────────────> │     ONLY run agent_gate.sh           │
 │  └─ hpc_guard.py hook        │   (dedicated key,   │         │                            │
 │      checks every shell cmd, │    own socket)      │         ▼                            │
 │      pre-checks job scripts  │                     │  agent_gate.sh  (allowlist)          │
 └──────────────────────────────┘                     │   rsync → rrsync, STAGE_DIR only     │
                                                      │   check / qsub → check_job_script.sh │
                                                      │   qstat, qdel (own jobs), jobs       │
                                                      │   ls/head/tail/cat (read roots only) │
                                                      │   run → short shell cmd, sandboxed   │
                                                      │   anything else → DENIED + logged    │
                                                      │         │ qsub (wrapped in sandbox)  │
                                                      │         ▼                            │
                                                      │  PBS job on a compute node           │
                                                      │   writes: project workdir only       │
                                                      │   input data: read-only (chmod a-w)  │
                                                      └──────────────────────────────────────┘
```

There are five layers. Each one assumes the others might fail:

| Layer | Where | Stops | Strength |
|---|---|---|---|
| Restricted SSH key + `agent_gate.sh` | HPC | Any command not on the allowlist: shells, `rm`, compute on the login node | **Enforced by sshd.** The main control. |
| Sandbox (`sandbox_exec`, Linux Landlock) | HPC: every job and every `run` command | Any write, truncation, rename or deletion outside the project's `workdir/`, by any tool; reads outside the configured folders; TCP except the ports you allow (so no ssh back to the login node) | **Enforced by the kernel**, from outside the job. See [docs/sandbox.md](docs/sandbox.md) |
| `check_job_script.sh` policy | HPC (run by the gate before `qsub`) | Oversized jobs, missing limits, disallowed PBS options (including `-o`/`-e`, which PBS writes outside the sandbox), missing `set -u`; too many jobs at once | Enforced |
| Read-only input data (`protect_data.sh`) | HPC filesystem | Overwriting inputs in `data/` by an upload (uploads aren't sandboxed); a second layer against jobs and human mistakes | **Enforced by the kernel**, but your own account (or a `chmod`) can undo it |
| Permission rules + `hpc_guard.py` | Local PC | Using your personal key or alias, `scp`, odd `ssh` options; catches bad job scripts before upload | Convenience and early warning |

See [docs/threat-model.md](docs/threat-model.md) for what this does **not** protect against.

## Repository layout

| Path | Goes where | Purpose |
|---|---|---|
| `hpc/bin/agent_gate.sh` | HPC: `~/.local/share/agent_gate/bin/` | The forced command. Parses the requested command and runs only allowlisted actions. |
| `hpc/bin/sandbox_exec` | HPC: `~/.local/share/agent_gate/bin/` | Runs a command that can write only inside given folders (Landlock). The gate wraps every job and `run` command in it. |
| `hpc/bin/check_job_script.sh` | HPC (and used locally by the hook) | Validates a PBS script: name prefix, resource caps, allowed directives, `set -u`. |
| `hpc/install.sh` | run on HPC | Copies the scripts, creates config and directories, prints the `authorized_keys` line. Never edits `authorized_keys` and never touches data. |
| `hpc/protect_data.sh` | run on HPC | Makes data directories read-only (dry run by default; `--undo` reverses). |
| `config/agent_gate.conf.example` | HPC: `~/.config/agent_gate/agent_gate.conf` (and a copy locally) | All limits and paths in one place. |
| `local/ssh/config.example` | PC: `~/.ssh/config` | The `hportalc` alias: dedicated key and its own ControlMaster socket. |
| `local/claude/settings.json.example` | PC (Claude Code): the project's `.claude/settings.json` | Allow/ask/deny rules, and registers the hook. |
| `local/claude/hooks/hpc_guard.py` | stays in this repo | Core PreToolUse hook for shell commands (used directly by Claude Code and wrapped by `hpc_guard_agy.py`). |
| `local/claude/hooks/hpc_guard.json.example` | next to the hook, as `hpc_guard.json` | Shared hook config: alias name and the paths to the config and checker. |
| `local/claude/CLAUDE.md.example` | the project's `CLAUDE.md` (Claude Code) or `AGENTS.md` (Antigravity) | Instructions telling the agent how to use the HPC. |
| `local/antigravity/hooks.json.example` | PC (Antigravity): the project's `.agents/hooks.json` | Registers the Antigravity PreToolUse hook for command and file tools. |
| `local/antigravity/hooks/hpc_guard_agy.py` | stays in this repo | Antigravity PreToolUse adapter: enforces file/command allow, ask and deny rules and wraps `hpc_guard.py`. |
| `local/antigravity/hooks/hpc_guard_agy.json.example` | next to the hook, as `hpc_guard_agy.json` | Optional Antigravity policy overrides (personal aliases, allow/ask subcommands, `allow_rsync`). |
| `templates/agent_job_template.sh` | used by the agent | Starting point for job scripts, based on your PBS template. |
| `tests/` | local only | Mock PBS commands and tests for the gate, checker, `sandbox_exec` (against real Landlock), `install.sh`, `protect_data.sh` and the hook. Run with `tests/run_tests.sh`. |
| `docs/` | reading | Setup guides and rollout plan (below). |

## Documentation

1. [docs/threat-model.md](docs/threat-model.md): what is protected, how, and the known gaps.
2. [docs/sandbox.md](docs/sandbox.md): the kernel-enforced write sandbox for jobs and `run`.
3. [docs/setup.md](docs/setup.md): **human, step by step on the PC and the HPC**: SSH aliases and the agent key, installing the gate, protecting data, and local settings/hooks for Claude Code or Antigravity.
4. [local/claude/CLAUDE.md.example](local/claude/CLAUDE.md.example): **agent side**: the workflow the agent follows.
5. [docs/rollout-plan.md](docs/rollout-plan.md): questions for HPC admins and a staged test plan.
6. [docs/projects.md](docs/projects.md): the per-project layout (`jobs/`, `logs/`, `workdir/`, `data/`), per-project job limits, and running several agent sessions at once.
7. [docs/worked-example.md](docs/worked-example.md): a full round trip: run a job, download outputs, upload derived files, run a second job.

## What the agent's session looks like

```bash
rsync -av hpc_jobs/agent_s1_hic_map.sh hportalc:projects/s1/jobs/   # hook pre-checks the script
ssh hportalc qsub projects/s1/jobs/agent_s1_hic_map.sh              # gate re-checks, submits → 1234.pbsserver
ssh hportalc qstat -f 1234.pbsserver                                # poll every few minutes
ssh hportalc tail -n 100 projects/s1/logs/agent_s1_hic_map.o1234    # read the output
```

## Running the tests

```bash
tests/run_tests.sh
```

They need only bash, python3 and coreutils. PBS commands and `rrsync` are replaced by mocks.

## Licence

MIT. See [LICENSE](LICENSE).
