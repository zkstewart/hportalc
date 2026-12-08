# Setup

This guide takes you through the whole setup in order. Some steps happen on your
PC and some on the HPC, so each step is marked:

- **[PC]**: run on your local PC (WSL), in a normal terminal.
- **[HPC]**: run on the HPC, logged in with your normal account.

You do every step yourself. The agent never performs any of them.

## Before you start

- Read [rollout-plan.md](rollout-plan.md), Stage 0, and get answers from your HPC
  admins, especially on automated SSH access and restricted (`command=`) keys.
- Make sure you understand SSH aliases (next section). Everything else builds on them.

### SSH aliases: your personal one and `hportalc`

An **SSH alias** is a named `Host` block in `~/.ssh/config` on your PC. It
bundles the connection details (server, username, key, and so on) under a short
name, so `ssh myname` means "connect using the settings in the `Host myname`
block". For example:

```
Host hpc
    HostName login.hpc.example.edu
    User <HPC_USER>
    IdentityFile ~/.ssh/id_ed25519
```

With that block, `ssh hpc` is the same as
`ssh -i ~/.ssh/id_ed25519 <HPC_USER>@login.hpc.example.edu`. Aliases also work
in `rsync` and `scp`, as in `rsync -av somefile hpc:somedir/`. The path after
`hpc:` is relative to your home directory on the HPC.

This setup uses **two** aliases that reach the same HPC account, with different keys:

| | Your personal alias (called `hpc` in this guide) | `hportalc` |
|---|---|---|
| Key | your normal key | a new key just for the agent |
| On the HPC it gets | a normal shell, with access to everything your account can see | only the gate (`agent_gate.sh`), and `rsync` limited to `STAGE_DIR` |
| Used by | you, for setup and your own work | the agent |

**Wherever this guide writes `hpc`, use your own personal alias** (or
`<HPC_USER>@<login-host>` if you don't have one). If you don't have a personal
alias yet, it's worth adding one in step 2.

Some files are deliberately outside `STAGE_DIR` (the gate config, for example)
so the agent can't change them. That means `hportalc` can't reach them either,
so setup steps that copy those files use `hpc`.

## 1. [PC] Create a dedicated key for the agent

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_hportalc_agent -C hportalc-agent
```

- Give it a passphrase if your workflow allows. You'd unlock it when opening the
  connection (step 9), and the agent then reuses that connection.
- On its own the key is useless: once step 6 is done, the HPC only lets it run the gate.
- **Don't** use `ssh-copy-id` to install it. That would add the key without the
  `command=` restriction, giving the agent a normal shell. Step 6 adds it correctly.

## 2. [PC] Add the SSH aliases

Copy the `Host hportalc` block from `local/ssh/config.example` into
`~/.ssh/config`, **above** any `Host *` block. ssh uses the first value it finds
for each setting, so a `Host *` block above it would take precedence. Then fill
in `HostName` (the login node) and `User`.

Two settings in that block matter for safety:

- `IdentitiesOnly yes` and `IdentityAgent none`: the alias only ever offers the
  agent key, even if your personal key is loaded in `ssh-agent`.
- `ControlPath ~/.ssh/cm-hportalc-agent-%C`: the shared-connection socket
  (see step 9) is unique to this alias. If it were shared with your personal
  alias, `ssh hportalc` could reuse your unrestricted connection and skip the gate.

If you don't have a personal alias yet, the commented-out `Host hpc` block at the
end of `local/ssh/config.example` is a starting point. If it uses
`ControlMaster`, give it a **different** `ControlPath`.

Don't try `ssh hportalc` yet. The HPC doesn't know the key until step 6.

## 3. [HPC] Get the repo onto the HPC

```bash
git clone https://github.com/zkstewart/hportalc.git ~/hportalc
```

Or copy it from your PC: `rsync -av /path/to/hportalc/ hpc:hportalc/` (run on
the PC, with your personal alias; `/path/to/hportalc` is wherever you cloned this repo).

## 4. [HPC] Install the gate

```bash
~/hportalc/hpc/install.sh --dry-run
```

```bash
~/hportalc/hpc/install.sh
```

This creates:

| Path | Contents | Agent can write? |
|---|---|---|
| `~/.local/share/agent_gate/bin/` | `agent_gate.sh`, `check_job_script.sh`, `sandbox_exec` | no |
| `~/.config/agent_gate/agent_gate.conf` | limits, paths, sandbox settings | no |
| `~/agent_jobs/` | `STAGE_DIR`: everything the agent can upload to (moves with `STAGE_DIR`, step 5) | yes (via rsync) |
| `~/agent_jobs/projects/<project>/jobs/` | job scripts, one folder per project listed in `PROJECTS` | yes |
| `~/agent_jobs/projects/<project>/logs/` | PBS stdout/stderr for that project (default output location) | yes |
| `~/agent_jobs/projects/<project>/workdir/` | job outputs; the only place jobs and `run` can write | yes |
| `~/.agent_gate/` | audit log, job ledger, copies of submitted scripts and their sandbox wrappers | no |

Check the "tools from a NON-login shell" section of the output. Forced commands
run without your login profile, so `qsub` may not be on `PATH`. If anything shows
as `MISSING`, find it in a login shell (`command -v qsub`) and put the absolute
path in `agent_gate.conf` (`QSUB=/opt/pbs/bin/qsub` and so on). The same applies
to `rrsync` (next section).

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

5. In `agent_gate.conf` (you'll open it in step 5), set
   `RRSYNC="$HPC_HOME/.local/share/agent_gate/bin/rrsync"` and keep
   `RRSYNC_OPTS=(-no-del -munge)`.

Re-running `install.sh` does not touch this file. It only replaces
`agent_gate.sh`, `check_job_script.sh` and `sandbox_exec`.

If your rsync is older than 3.2.4, `rrsync` may be a Perl script under
`/usr/share/doc/rsync/scripts/`. The old Perl version does not support `-no-del`
or `-munge`, so set `RRSYNC_OPTS=()`. `agent_gate.sh` still filters
`--delete`/`--del`/`--remove-source-files` and the `-L`/`-K` symlink-following
flags itself before invoking `rrsync`. Without `-munge`, the gate also refuses
uploads that preserve symlinks (`rsync -a`/`-l`), because an uploaded symlink in
`projects/<project>/logs/` could make PBS write job output outside `STAGE_DIR`. In that setup, tell
the agent to upload with `rsync -rt` instead.

## 5. [HPC] Review the config

```bash
nano ~/.config/agent_gate/agent_gate.conf
```

- `HPC_HOME`: leave it as your home directory. It's only shorthand inside this
  file, and `STATE_DIR` (the ledger and audit log) should stay in home, off
  scratch storage that may be purged.
- `STAGE_DIR`: the only directory the agent can write to, and the root of every
  relative path it uses. It defaults to `~/agent_jobs`. If you want a single
  working directory on `/scratch` where the agent can both upload inputs/scripts
  and download job outputs, point `STAGE_DIR` there, for example
  `/scratch/<HPC_USER>/agent_work` (see [projects.md](projects.md) for the
  per-project layout inside it).
  - Make it a **new, dedicated directory**, not a parent of your input data. The
    agent can overwrite any file in `STAGE_DIR` by uploading over it (only
    `--delete` is blocked), so inputs must live outside it, or at least be
    read-only (step 7).
  - The gate refuses to start if `STAGE_DIR` is `/`, `$HOME` or anything above
    it, `/home`, `/scratch` or `/scratch/$USER`.
  - If you change it after step 4, re-run `install.sh` to create it with
    private permissions.
- `PROJECTS`: one name per agent session, for example one per sample. Job
  scripts go in `projects/<name>/jobs/`, and only listed projects can submit.
  See [projects.md](projects.md). Nothing can be submitted until you list at
  least one.
- `MAX_ACTIVE_JOBS_PER_PROJECT` / `MAX_ACTIVE_JOBS`: queued-or-running jobs per
  project (default 5), and an optional total across all projects (default 0,
  no total). How many projects you keep busy at once is up to you.
- Other `MAX_*`: match your HPC's limits and your own comfort level. The
  defaults are 48h, 24 cpus and 220G per job.
- `READ_ROOTS`: extra directories the agent may read besides `STAGE_DIR`, with
  `ls`/`cat`/`head`/`tail` and from inside jobs and `run`. Project inputs and
  workdirs already live in `STAGE_DIR`, so usually leave it as it is.
- `SANDBOX_READ_ROOTS` (required): the folders jobs and `run` may read besides
  `STAGE_DIR` and `READ_ROOTS`: system folders, the cluster's software tree, and
  the tool folders and shell profile files in your home that jobs use. Every job
  and `run` command is sandboxed ([sandbox.md](sandbox.md)): writes only inside
  its project's `workdir/`, reads only these. The sandbox needs Linux Landlock
  ABI 4+; `install.sh` reports the login node's value, and a compute node
  without it stops jobs at start-up. `SANDBOX_NET_PORTS` lists the TCP ports
  jobs may reach (default 80 and 443).
- `ENABLE_RUN` and `RUN_*`: lets the agent run short shell
  commands on the login node (`ssh hportalc run PROJECT ...`), capped in time,
  CPU, memory and output. Set `ENABLE_RUN=0` if your site's policy rules out
  even that.
- `ALLOWED_PBS_OPTS` / `ALLOWED_RESOURCES` / `REQUIRE_NOUNSET`:
  adjust if your pipeline needs additional PBS options, queues (`ALLOWED_QUEUES`),
  or resource keys.

When you're done, re-run `~/hportalc/hpc/install.sh --dry-run` and check that the
"NON-login shell" section now shows every tool as found, including any you set
by absolute path.

## 6. [HPC] Authorise the agent key

This is the step that ties the agent key to the gate. You need the **public**
key from step 1. On your PC, print it:

```bash
cat ~/.ssh/id_ed25519_hportalc_agent.pub
```

Then, on the HPC, append **one line** to `~/.ssh/authorized_keys`. The installer
printed it with the right path; replace `ssh-ed25519 AAAA… hportalc-agent` with
the line you just printed:

```
command="/home/<HPC_USER>/.local/share/agent_gate/bin/agent_gate.sh",restrict ssh-ed25519 AAAA… hportalc-agent
```

- `command="…"` makes sshd run the gate whatever the agent asks for.
- `restrict` turns off port, agent and X11 forwarding and terminals.
- Optional: put `from="203.0.113.7"` (your PC's public IP or institution range)
  in front of `command=`, so the key only works from there. Comma-separate the
  options: `from="…",command="…",restrict ssh-ed25519 …`

Check permissions (sshd ignores keys in group- or world-writable files):

```bash
chmod 700 ~/.ssh
```

```bash
chmod 600 ~/.ssh/authorized_keys
```

> Some HPCs manage `authorized_keys` centrally or disable `command=` options.
> If that's the case, this design needs admin help; see rollout-plan.md.

## 7. [HPC] Protect your data

```bash
~/hportalc/hpc/protect_data.sh /scratch/<HPC_USER>/agent_work/projects/sampleA/data
```

That's a dry run. Re-run with `--apply` once the list looks right. Use `--undo`
when *you* need to change something.

Do **not** protect the pipeline's work directory. Jobs need to write there.
`protect_data.sh` works recursively, so protect `projects/<project>/data/`, not
the whole project folder: its `jobs/`, `logs/` and `workdir/` must stay
writable (see [projects.md](projects.md)).

## 8. [PC] Copy the gate config to your PC

The local hook checks job scripts before they're uploaded. Give it the same
config the HPC uses, so both sides agree on the limits:

```bash
mkdir -p ~/.config/agent_gate
```

```bash
rsync -av hpc:.config/agent_gate/agent_gate.conf ~/.config/agent_gate/
```

Use your **personal** alias here: the config is outside `STAGE_DIR`, so
`hportalc` can't reach it. Repeat this whenever you change the config on the HPC.

## 9. [PC] Open the connection and say hello

The `hportalc` alias shares one SSH connection (a "master connection") between
all of the agent's commands. That means fewer logins on the login node, and any
password or 2FA prompt only once. If your HPC needs a password or 2FA, the agent
can't answer the prompt, so open the master connection yourself:

```bash
ssh -fN hportalc
```

It stays up for `ControlPersist` (4h) after the last use. If you enabled
`BatchMode yes` in `Host hportalc` (recommended, so the agent fails fast instead
of hanging when the connection has expired), open it with:

```bash
ssh -o BatchMode=no -fN hportalc
```

If key-only login works without prompts, opening it yourself is optional.

Now check that the gate answers:

```bash
ssh hportalc help
```

You should see the gate's list of allowed commands, not a shell prompt.

Check or close the master connection with:

```bash
ssh -O check hportalc
```

```bash
ssh -O exit hportalc
```

## 10. [PC, HPC] Smoke test

Before letting the agent use it, drive the gate yourself, mostly from your PC: work
through [rollout-plan.md](rollout-plan.md), Stage 2. It checks that the gate
refuses what it should, that a tiny job runs, and that the audit log records it all.

## 11. [PC] Local agent settings and hook

Set this up in a **scratch project** first (rollout-plan.md, Stage 3), not your
real pipeline. Move to the real project once a few trial runs have gone cleanly
(Stage 4). Follow the section below for **Claude Code** or **Antigravity** (or
both, if you use both in the same project).

### Option A: Claude Code

In the project folder:

1. Merge `local/claude/settings.json.example` into `.claude/settings.json`
   (or `.claude/settings.local.json` if you don't want it committed; if the
   file already exists, merge the lists rather than overwriting it). Replace
   every `/path/to/hportalc` with where you cloned this repo. The hook command
   and the deny rules that protect the repo depend on it.
   - In the `Edit(…)`/`Write(…)` rules, **keep the leading `//`**:
     `Edit(//home/<you>/github/hportalc/**)`. Claude Code reads a single leading
     `/` as relative to the project folder, so `Edit(/home/…)` would protect a
     path that doesn't exist and leave the repo editable. `~/` also works:
     `Edit(~/github/hportalc/**)`.
   - The hook's `command` is an ordinary shell command, so it takes a normal
     absolute path (one `/`).
2. Optional: the hook's defaults (alias `hportalc`, config at
   `~/.config/agent_gate/agent_gate.conf`, and this repo's own
   `check_job_script.sh`) suit this guide, so it needs no config file. To change
   them, copy `local/claude/hooks/hpc_guard.json.example` to
   `local/claude/hooks/hpc_guard.json` (in this repo, next to the hook) and edit it.
3. Add the contents of `local/claude/CLAUDE.md.example` to the project's
   `CLAUDE.md`. Fill in its "This session" section (the project name and
   your `STAGE_DIR`), and replace `/path/to/hportalc`.

Then start a **new** conversation in the project: Claude Code reads settings and
hooks when a session starts. Check that `ssh hportalc help` runs without a
prompt and that `ssh hpc ls` (your personal alias) is refused.

For example, for a project at `~/projects/myproject`:

```
~/projects/myproject/
├── CLAUDE.md                     ← from local/claude/CLAUDE.md.example
├── .claude/settings.local.json   ← from local/claude/settings.json.example
└── hpc_jobs/                     ← the agent writes job scripts here
```

### Option B: Antigravity

Antigravity uses `.agents/hooks.json` for lifecycle hooks (which return
`"allow"`, `"ask"`, or `"deny"` decisions for both command and file tools) and
auto-discovers `AGENTS.md` or `GEMINI.md` rather than `CLAUDE.md`.

In the project folder:

1. Copy `local/antigravity/hooks.json.example` to `.agents/hooks.json` (if the
   file already exists, merge the `"hportalc-guard"` entry into the top-level
   JSON object). Replace `/path/to/hportalc` with where you cloned this repo.
2. Optional: `hpc_guard_agy.py` wraps `local/claude/hooks/hpc_guard.py`, so it
   automatically shares `local/claude/hooks/hpc_guard.json` (for `agent_alias`,
   `gate_conf` and `checker`) and automatically protects this repo from edits.
   To change your personal alias (default `hpc`), or to move `qsub`/`qdel`/
   `rsync` from `ask` to `allow` after Stage 3, copy
   `local/antigravity/hooks/hpc_guard_agy.json.example` to
   `local/antigravity/hooks/hpc_guard_agy.json` (next to the hook) and edit it.
3. Copy `local/claude/CLAUDE.md.example` into the project's `AGENTS.md` (or
   `GEMINI.md`), filling in its "This session" section and `/path/to/hportalc`.
   If the project already has a `CLAUDE.md` for Claude Code, symlink it instead
   (`ln -s CLAUDE.md AGENTS.md`) to keep a single copy.

Then start a **new** conversation (or turn) in the project and check that
`ssh hportalc help` runs without a prompt and that `ssh hpc ls` is refused.

For example, for a project at `~/projects/myproject`:

```
~/projects/myproject/
├── AGENTS.md                     ← from CLAUDE.md.example (or symlink → CLAUDE.md)
├── .agents/hooks.json            ← from local/antigravity/hooks.json.example
└── hpc_jobs/                     ← the agent writes job scripts here
```

In both setups, the hooks, checker and gate config stay where they are (this
repo and `~/.config/agent_gate/`); the project needs no copies.

### What the permission rules do

| Rule set | Commands | Why |
|---|---|---|
| allow | `ssh hportalc help/jobs/check/qstat/ls/head/tail/cat/run` | Read-only, or (`run`) sandboxed and capped, so no prompt needed |
| ask | `ssh hportalc qsub/qdel`, `rsync` | You approve each submission while trialling. Move `qsub` to allow once you trust the setup (in `.claude/settings.json` for Claude Code, or `hpc_guard_agy.json` for Antigravity). |
| deny | `ssh hpc`, `scp`, `sftp`, `ssh-add`, `ssh-keygen`; reading or editing `~/.ssh`, the gate config and this repo | Keeps the agent off your personal access and its own rules |

Change `ssh hpc` in the deny list (`.claude/settings.json` or `personal_aliases`
in `hpc_guard_agy.json`) to your personal alias.

### What the hook does

`hpc_guard.py` runs before every shell command (`Bash` in Claude Code; wrapped
by `hpc_guard_agy.py` for `run_command` in Antigravity, where `hpc_guard_agy.py`
also enforces the file and command allow/ask/deny tiers):

- blocks any `ssh`/`rsync` to hosts other than `hportalc`, and any `scp`/`sftp`;
- blocks `ssh` options with `hportalc` (they could select another key or socket)
  and `rsync -e/--rsh/--rsync-path`;
- blocks commands mentioning `~/.ssh`, `ssh-add`, `ssh-keygen`;
- blocks `ssh`/`rsync` hidden in `$( )`, backticks, `bash -c`, `xargs`, etc.;
- **before an upload**, runs `check_job_script.sh` on each `.sh` bound for
  `projects/<project>/jobs/` and blocks the upload if a script would be rejected
  on the HPC. Other files, helper scripts included, upload unchecked: jobs run
  sandboxed, so what they call can't write outside the workdir;
- allows `$( )` inside single quotes, as in `ssh hportalc run P 'wc -l $(ls)'`:
  that text is expanded on the HPC, inside the sandbox, not on your PC.

Test without the HPC, from this repo's directory:

```bash
# Claude Code hook
echo '{"tool_name":"Bash","tool_input":{"command":"ssh hpc ls"}}' | python3 local/claude/hooks/hpc_guard.py; echo "exit=$?"
```

That should print `BLOCKED` and `exit=2`.

```bash
# Antigravity hook
echo '{"toolCall":{"name":"run_command","args":{"CommandLine":"ssh hpc ls"}},"cwd":"."}' | python3 local/antigravity/hooks/hpc_guard_agy.py
```

That should print JSON with `"decision": "deny"`.

## Don't

- Don't run Claude Code with permission bypass enabled (or disable the
  Antigravity `hportalc-guard` hook) when this is set up. The local ask and
  deny rules stop applying.
- Don't load the agent key into `ssh-agent` for other uses.
- Don't add the agent key anywhere else (GitHub, other servers).

## Maintenance

- **[HPC]** Update the scripts with `git pull` in `~/hportalc`, then re-run
  `install.sh`. Old copies are kept as `*.~N~`. Your config and `rrsync` are left alone.
- **[PC]** After changing `agent_gate.conf` on the HPC, copy it down again (step 8).
- **[HPC]** The audit log grows slowly. Rotate it whenever you like:
  `mv ~/.agent_gate/gate.log{,.1}`.
- **Revoke access:** on the HPC, delete (or comment out) the agent's line in
  `~/.ssh/authorized_keys`. On the PC, `ssh -O exit hportalc` closes any open
  connection.
