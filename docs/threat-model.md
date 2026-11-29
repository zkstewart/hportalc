# Threat model

## What we are protecting against

This setup is designed for **mistakes**, not malice: an agent that misreads a
path, writes `rm -rf "$DIR/"` with an empty `$DIR`, starts a 40-core job on the
login node, or floods the queue. It assumes the agent is generally
cooperative but fallible. It also assumes the agent may *try alternatives*
when blocked, so the important limits are enforced outside the agent's control.

| Concern | Main control | Backup |
|---|---|---|
| Deleting or overwriting data outside the workdir | **Sandbox** (`SANDBOX=1`): every job and `run` command can write only inside its project's `workdir/`, enforced by the kernel ([sandbox.md](sandbox.md)) | Read-only permissions on inputs (`protect_data.sh`); gate has no `rm`/`mv`; without the sandbox, the denylist and `workdir_rm` |
| Running computation on the login node | Forced command: the key can only run the gate, which allows only light commands | `cat` capped at 1 MiB, `head`/`tail` line caps, `ls` without `-R`; `run` capped in wall time, CPU seconds, memory and output, at nice 19, one at a time per project |
| Oversized or runaway jobs | `check_job_script.sh` caps (cpus, mem, walltime, arrays) | Max active jobs per project (only projects you list can submit); every submission logged with a copy of the script |
| Agent touching *your* jobs | `qdel` only accepts job IDs in the gate's ledger | Job name prefix `agent_` makes agent jobs obvious in `qstat` |
| Agent using your personal key or alias | `IdentitiesOnly`/`IdentityAgent none` on the alias; separate ControlPath | Claude Code deny rules for `~/.ssh/**`, `ssh hpc`, `ssh-add`; hook blocks other hosts and ssh options |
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
all other commands, shell syntax such as `;`, `|`, `$( )` or quotes is rejected
outright, so there is no way to chain an extra command onto an allowed one.

Your normal key (a separate line in `authorized_keys`) is unaffected.

## Known gaps (read these)

1. **Jobs run as you.** *With `SANDBOX=1` this gap is closed for writes: see
   [sandbox.md](sandbox.md) for what the sandbox does and does not cover
   (permission changes, reads unless `SANDBOX_READ_ROOTS` is set, non-TCP
   traffic). The rest of this item describes `SANDBOX=0`.* A PBS job has all of
   your filesystem permissions. The denylist in `check_job_script.sh` is pattern matching. It catches honest
   mistakes but can be dodged deliberately (`R=rm; $R -rf`, a helper script, Python's
   `shutil.rmtree`). It also only scans the submitted script, not programs it
   calls. **Read-only data is the real protection for inputs.** Anything that is
   writable (the work directory) can be damaged by a job. `workdir_rm` makes
   deletion inside `projects/<project>/workdir/` deliberate and contained, by
   checking the real, resolved paths when the job runs (see projects.md), but
   it also means a job *can* empty its project's workdir.

2. **A job could edit the gate itself.** *Closed by `SANDBOX=1`: a sandboxed job
   cannot write `~/.ssh`, the config or the gate's files, and cannot open TCP
   connections except to the allowed ports, so it cannot ssh to the login node to
   get round the sandbox.* Without the sandbox: because jobs run as you, a job could in
   principle rewrite `~/.ssh/authorized_keys` or `agent_gate.conf`. The denylist
   rejects scripts that mention `.ssh`, `authorized_keys` or `agent_gate`, but
   that is the same weak kind of check. Mitigations:
   - review the audit log and `~/.agent_gate/submitted/` (exact copies of every
     submitted script) during the trial period;
   - keep `qsub` on "ask" in Claude Code so you approve each submission at first;
   - **strongest:** run the agent under a **separate HPC account** (a service or
     project user) that has read-only group access to your data. Then neither the
     gate nor jobs can touch your files or your keys. Ask your HPC admins whether
     this is possible.
   - **container alternative:** if a separate account is not available, wrapping
     job payloads in rootless Apptainer/Singularity (`--containall --no-home
     --bind $WORKDIR:$WORKDIR --bind $INPUTS:$INPUTS:ro`) hides `~/.ssh`,
     `~/.config/agent_gate`, and everything outside the explicitly bound paths
     from compute jobs. This only protects you if the gate enforces it. If the
     agent writes the job script itself, it can simply leave the wrapper out. To
     make it binding, the gate would submit a fixed wrapper job that runs the
     agent's payload inside the container. That's not implemented here.

3. **Read-only can be undone by you.** `chmod -R u+w` restores write access. The
   gate never runs `chmod`, and job scripts calling it are rejected, but see
   gap 1.

4. **The local layer is advisory.** Claude Code permission rules and the hook can
   be misconfigured or bypassed, for example by running Claude Code in a "bypass
   permissions" mode. Do not run in bypass mode with this setup. Everything that
   matters is enforced on the HPC.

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
- `~/.agent_gate/workdir_rm.log`: every `workdir_rm` deletion attempt: time, OK/FAIL, job ID, project, resolved path.
- `~/.agent_gate/submitted/<jobid>.sh`: an exact copy of each script as it was submitted.

Locally, Claude Code keeps its own transcript of every command it ran.

## Revoking access

Delete (or comment out) the agent's line in `~/.ssh/authorized_keys` on the HPC.
That takes effect for new connections immediately. To also cut an existing
multiplexed connection, run `ssh -O exit hportalc` locally, or kill the user's
`sshd` session for that key on the HPC.
