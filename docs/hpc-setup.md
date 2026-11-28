# HPC-side setup (human)

Everything here is done **by you, logged in with your normal account**. The
agent never performs these steps.

## 0. Before you start

- Read [rollout-plan.md](rollout-plan.md) and get answers from your HPC admins,
  especially on automated SSH access and forced-command keys.
- Generate the agent's key on your PC first (see [local-setup.md](local-setup.md),
  step 1). You'll need the **public** key here.

## 1. Get the repo onto the HPC

```bash
git clone <your remote for hportalc> ~/hportalc
```

Or copy it with your personal account: `rsync -av ~/github/hportalc/ hpc:hportalc/`.

## 2. Install the gate

```bash
~/hportalc/hpc/install.sh --dry-run
```

```bash
~/hportalc/hpc/install.sh
```

This creates:

| Path | Contents | Agent can write? |
|---|---|---|
| `~/.local/share/agent_gate/bin/` | `agent_gate.sh`, `check_job_script.sh` | no |
| `~/.config/agent_gate/agent_gate.conf` | limits, paths, denylist | no |
| `~/agent_jobs/jobs/` | job scripts the agent uploads | yes (via rsync) |
| `~/agent_jobs/logs/` | PBS stdout/stderr (default output location) | yes |
| `~/.agent_gate/` | audit log, job ledger, copies of submitted scripts | no |

Check the "tools from a NON-login shell" section of the output. Forced commands
run without your login profile, so `qsub` may not be on `PATH`. If anything shows
as `MISSING`, find it in a login shell (`command -v qsub`) and put the absolute
path in `agent_gate.conf` (`QSUB=/opt/pbs/bin/qsub` and so on). The same applies
to `rrsync`. If your rsync is older than 3.2.4, `rrsync` may be a Perl script under
`/usr/share/doc/rsync/scripts/`. If it isn't present at all, copy one into
`~/.local/share/agent_gate/bin/` and point `RRSYNC` at it. Note that the old Perl
version does not support `-no-del` or `-munge`, so set `RRSYNC_OPTS=()` —
`agent_gate.sh` still filters `--delete`/`--del`/`--remove-source-files` and
`-L`/`-K` symlink-following flags itself before invoking `rrsync`. Without
`-munge`, the gate also refuses uploads that preserve symlinks (`rsync -a`/`-l`),
because an uploaded symlink in `logs/` could make PBS write job output outside
`STAGE_DIR`. In that setup, tell the agent to upload with `rsync -rt` instead.

### Installing `rrsync` when it is missing

Many distributions ship rsync without its `rrsync` helper, so `rrsync` gives
"command not found" even on a modern rsync. If your rsync is 3.2.4 or newer,
install the matching `rrsync` (a short Python 3 script from the rsync source) yourself:

1. Check what a non-login shell sees (forced commands don't load modules):

   ```bash
   env -i PATH=/usr/bin:/bin bash -c 'command -v rsync; rsync --version | head -1; python3 --version'
   ```

2. Download the `rrsync` matching that rsync version (here 3.2.7):

   ```bash
   curl -fL -o ~/.local/share/agent_gate/bin/rrsync https://raw.githubusercontent.com/RsyncProject/rsync/v3.2.7/support/rrsync
   ```

3. Read it, and make sure its `RSYNC = '…'` line matches the path from step 1:

   ```bash
   grep -n "^RSYNC =" ~/.local/share/agent_gate/bin/rrsync
   ```

4. Make it executable, and check that `-h` lists `-munge` and `-no-del`:

   ```bash
   chmod 700 ~/.local/share/agent_gate/bin/rrsync
   ```

   ```bash
   ~/.local/share/agent_gate/bin/rrsync -h
   ```

5. In `agent_gate.conf`, set
   `RRSYNC="$HPC_HOME/.local/share/agent_gate/bin/rrsync"` and keep
   `RRSYNC_OPTS=(-no-del -munge)`.

Re-running `install.sh` does not touch this file. It only replaces
`agent_gate.sh` and `check_job_script.sh`.

## 3. Review the config

```bash
nano ~/.config/agent_gate/agent_gate.conf
```

- `STAGE_DIR`: defaults to `~/agent_jobs`. If you want a single working directory
  on `/scratch` where the agent can both upload inputs/scripts and download job
  outputs via `rsync`, point `STAGE_DIR` there (keeping `STATE_DIR` outside it,
  e.g. `~/.agent_gate`). Make it a **new, dedicated directory**, not a parent of
  your input data. The agent can overwrite any file in `STAGE_DIR` by uploading
  over it (only `--delete` is blocked), so inputs must live outside it, or at least
  be read-only via `protect_data.sh`.
  The gate refuses to start if `STAGE_DIR` is `/`, `$HOME` or anything above it,
  `/home`, `/scratch` or `/scratch/$USER`. Use a subdirectory such as
  `/scratch/<HPC_USER>/agent_work`. Keep `HPC_HOME` pointing at your home directory:
  `STATE_DIR` (the ledger and audit log) should stay off purged scratch storage.
- `MAX_*`: match your HPC's limits and your own comfort level. The defaults
  follow the notes in your PBS template (48h, 24 cpus, 220G) and allow 5 jobs at once.
- `READ_ROOTS`: add directories the agent should be able to `ls`/`tail`, such as
  the pipeline work directory. Leave out raw data directories unless needed.
- `DENY_PATTERNS` / `ALLOWED_PBS_OPTS` / `ALLOWED_RESOURCES` / `REQUIRE_NOUNSET`:
  adjust if your pipeline needs additional PBS options, queues (`ALLOWED_QUEUES`),
  or resource keys.

**Then copy this file to your PC** as `~/.config/agent_gate/agent_gate.conf`, so
the local hook checks scripts against the same limits:

```bash
rsync -av hpc:.config/agent_gate/agent_gate.conf ~/.config/agent_gate/
```

(Run that on your PC, using your personal alias.)

## 4. Authorise the agent key

Append **one line** to `~/.ssh/authorized_keys`. The installer prints it with the
right path. Paste the agent's public key in place of `AAAA…`:

```
command="/home/<HPC_USER>/.local/share/agent_gate/bin/agent_gate.sh",restrict ssh-ed25519 AAAA… hportalc-agent
```

Optional: put `from="203.0.113.7"` (your PC's public IP or institution range) in
front of `command=` so the key only works from there. Comma-separate the options:
`from="…",command="…",restrict ssh-ed25519 …`

Check permissions (sshd ignores keys in group- or world-writable files):

```bash
chmod 700 ~/.ssh
```

```bash
chmod 600 ~/.ssh/authorized_keys
```

> Some HPCs manage `authorized_keys` centrally or disable `command=` options.
> If that's the case, this design needs admin help; see rollout-plan.md.

## 5. Protect your data

```bash
~/hportalc/hpc/protect_data.sh /scratch/<HPC_USER>/myproject/{reads,assembly,reference}
```

That's a dry run. Re-run with `--apply` once the list looks right. Use `--undo`
when *you* need to change something.

Do **not** protect the pipeline's work directory. Jobs need to write there.

## 6. Smoke test from your PC

See [rollout-plan.md](rollout-plan.md), stage 2.

## Maintenance

- Update the scripts with `git pull`, then re-run `install.sh` (old copies are kept as `*.~N~`).
- The audit log grows slowly. Rotate it whenever you like: `mv ~/.agent_gate/gate.log{,.1}`.
- Revoke access: remove the line from `authorized_keys`.
