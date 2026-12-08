# Threat model

## What we are protecting against

This setup is designed for **mistakes**, not malice: an agent that misreads a
path, writes `rm -rf "$DIR/"` with an empty `$DIR`, starts a 40-core job on the
login node, or floods the queue. It assumes the agent is generally
cooperative but fallible. It also assumes the agent may *try alternatives*
when blocked, so the important limits are enforced outside the agent's control.

| Concern | Main control | Backup |
|---|---|---|
| Deleting or overwriting data outside the workdir | **Sandbox**: every job and `run` command can write only inside its project's `workdir/`, enforced by the kernel ([sandbox.md](sandbox.md)) | Read-only permissions on inputs (`protect_data.sh`), which also covers uploads; gate has no `rm`/`mv` |
| Exposing data the agent must not see | **Sandbox** read limits: jobs and `run` read only `SANDBOX_READ_ROOTS`, `STAGE_DIR` and `READ_ROOTS` | `ls`/`cat`/`head`/`tail` only inside `STAGE_DIR` and `READ_ROOTS` (with `run` enabled, `run` can read the system folders too, so these are conveniences rather than a further limit) |
| Running computation on the login node | Forced command: the key can only run the gate, which allows only light commands; `run` is capped in wall time, CPU seconds, memory and output, at nice 19, one at a time per project | `cat` capped at 1 MiB, `head`/`tail` line caps |
| A job writing outside its project through PBS | PBS writes `-o`/`-e` files itself, outside the sandbox, so `#PBS -o`/`-e` are rejected; output always goes to `projects/<project>/logs/` | |
| Oversized or runaway jobs | `check_job_script.sh` caps (cpus, mem, walltime, arrays) | Max active jobs per project (only projects you list can submit); every submission logged with a copy of the script |
| Agent touching *your* jobs | `qdel` only accepts job IDs in the gate's ledger | Job name prefix `agent_` makes agent jobs obvious in `qstat` |
| Agent using your personal key or alias | `IdentitiesOnly`/`IdentityAgent none` on the alias; separate ControlPath | Local deny rules (Claude Code `settings.json` or Antigravity `hpc_guard_agy.py`) for `~/.ssh/**`, `ssh hpc`, `ssh-add`; hook blocks other hosts and ssh options |
| Agent loosening its own rules | Gate config and state live outside the upload directory | Local deny rules on editing `~/.config/agent_gate` and this repo |

## How the forced command works

In `~/.ssh/authorized_keys`, a line like

```
command="/home/you/.local/share/agent_gate/bin/agent_gate.sh",restrict ssh-ed25519 AAAA… hportalc-agent
```

means that when someone authenticates **with that key**, sshd runs
`agent_gate.sh` no matter what command was requested. The requested command is
only passed in `$SSH_ORIGINAL_COMMAND`. `restrict` also disables port, agent and
X11 forwarding and PTY allocation. The gate splits the request into words and
never `eval`s it. For `rsync`, the gate verifies `--server`, blocks destructive
and symlink-following flags (`--delete*`, `--del`, `--remove-source-files`,
`-L`/`-K`), and hands off to `rrsync -no-del -munge` rooted at `STAGE_DIR`. For
all other commands except `run`, shell syntax such as `;`, `|`, `$( )` or quotes
is rejected outright, so there is no way to chain an extra command onto an
allowed one. `run` is the one verb whose argument is shell: it is handed to
`bash -c` only inside `sandbox_exec`, with no TCP, writes only in the project's
workdir, and caps on time, CPU, memory and output.

Your normal key (a separate line in `authorized_keys`) is unaffected.

## Known gaps (read these)

1. **What the sandbox leaves open.** Jobs run as you, but inside
   `sandbox_exec`, so they can't write outside their project's workdir, read
   outside `SANDBOX_READ_ROOTS`/`STAGE_DIR`/`READ_ROOTS`, or reach TCP ports
   other than the allowed ones ([sandbox.md](sandbox.md)). Still open:
   - **the workdir itself:** a job can delete everything in its own project's
     `workdir/`. Copy out, or protect with `protect_data.sh`, results that matter;
   - **permission, ownership and timestamp changes** outside the workdir: Landlock
     doesn't cover them, so a job or `run` command could `chmod` an input folder.
     That deletes nothing, and a job still can't write there afterwards; only an
     upload could then overwrite it;
   - **what the read roots expose:** everything under `SANDBOX_READ_ROOTS`, so
     keep it to system and tool folders;
   - **non-TCP traffic** (UDP, for example). DNS works, so a job can still make
     some network requests.

2. **Uploads aren't sandboxed.** rsync runs through `rrsync`, rooted at
   `STAGE_DIR`, with `--delete` refused, but an upload can still overwrite any
   writable file there, including `projects/<project>/data/`. That is why inputs
   are made read-only with `protect_data.sh`, and why the agent uploads to new,
   versioned folders.

3. **Read-only can be undone by you.** `chmod -R u+w` restores write access. The
   gate itself never runs `chmod`, but jobs and `run` can (see gap 1).

4. **The local layer is advisory.** Local permission rules and hooks (Claude Code
   `settings.json` / `hpc_guard.py` or Antigravity `.agents/hooks.json` /
   `hpc_guard_agy.py`) can be misconfigured or bypassed, for example by running
   Claude Code in a "bypass permissions" mode or disabling the Antigravity hook.
   Do not bypass local guards with this setup. Everything that matters is
   enforced on the HPC.

5. **No backups.** Nothing here replaces backups or snapshots. Find out whether
   your `/scratch` is backed up (usually not) and whether it has a purge policy.

6. **Login-node load from SSH itself.** Each SSH session costs the login node a
   little. ControlMaster reuses one connection, and the agent instructions ask for
   polling every few minutes at most. The gate does not rate-limit; add that if
   your admins ask.

## Audit trail

On the HPC:

- `~/.agent_gate/gate.log`: one line per request: time, client IP, ALLOW/DENY/FAIL, the command, details.
- `~/.agent_gate/ledger.tsv`: every submitted job: time, job ID, script SHA-256, path.
- `~/.agent_gate/submitted/<jobid>.sh`: an exact copy of each script as it was submitted, and
  `<jobid>.wrapper.sh`, the sandbox wrapper PBS actually ran.
- `~/.agent_gate/scripts/<sha256>.sh`: the read-only copy each wrapper runs.

Locally, Claude Code and Antigravity each keep their own conversation transcript
of every command they ran.

## Revoking access

Delete (or comment out) the agent's line in `~/.ssh/authorized_keys` on the HPC.
That takes effect for new connections immediately. To also cut an existing
multiplexed connection, run `ssh -O exit hportalc` locally, or kill the user's
`sshd` session for that key on the HPC.
