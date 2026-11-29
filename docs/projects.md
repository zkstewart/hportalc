# Projects: layout and running several sessions at once

Every agent session works on one **project**, such as one sample. A project
gives that session its own folder for job scripts, logs and outputs, its own job
limit, and the one place where its jobs may delete things. Several sessions can
then run side by side without overwriting each other's scripts or competing for
one shared job allowance.

## The layout

Everything sits inside `STAGE_DIR`:

```
$STAGE_DIR/projects/
├── sampleA/
│   ├── jobs/           ← this session's job scripts               (created by the gate)
│   ├── logs/           ← PBS stdout/stderr for those jobs          (created by the gate)
│   ├── workdir/        ← job outputs; the only place deletes work  (created by the gate)
│   ├── data/           ← inputs, read-only                         (yours)
│   │   ├── hic/
│   │   ├── hifiasm/
│   │   └── ...
│   └── whatever_else/  ← anything else you keep here               (yours)
└── sampleB/
    └── ...
```

What the gate **enforces**:

- `qsub` and `check` only accept scripts under `projects/<project>/jobs/`, and
  only for projects listed in `PROJECTS` in `agent_gate.conf`.
- Jobs are submitted from `projects/<project>/logs/`, so PBS writes their output
  there unless the script sets `-o`/`-e`.
- At most `MAX_ACTIVE_JOBS_PER_PROJECT` queued or running jobs per project
  (default 5). An optional overall cap, `MAX_ACTIVE_JOBS`, applies across all
  projects (default 0, meaning no overall cap).
- With `SANDBOX=1` (the default), every job, and every `run` command, can write
  only inside its own `projects/<project>/workdir/`, enforced by the kernel
  ([sandbox.md](sandbox.md)). So `rm -rf` is allowed in job scripts, and
  `jobs/`, `logs/`, `data/` and other projects are out of reach of any job.
- Without the sandbox, job scripts can't use `rm -r`, `find -delete` and similar.
  Instead they can call `workdir_rm`, which only deletes inside that job's own
  `projects/<project>/workdir/` (see below).
- `ssh hportalc jobs <project>` lists that project's jobs.

What is **convention** (the agent follows it because its `CLAUDE.md` says so):

- inputs live in `projects/<project>/data/` and are read-only;
- jobs write their outputs under `projects/<project>/workdir/`;
- job names include the project: `#PBS -N agent_<project>_<step>`. Then
  `qstat` shows which project each job belongs to, and log files are easy to match up;
- a session only cancels (`qdel`) its own project's jobs.

## Deleting inside the workdir: `workdir_rm`

With `SANDBOX=1` this helper is optional: plain `rm -rf` inside the workdir
works, and anything outside it is refused by the kernel. It is still installed,
and logs to `<workdir>/.workdir_rm.log` inside a sandboxed job.

Without the sandbox, pipelines that need to clear out a failed step or large
intermediates can't use plain `rm -r`: it stays banned, because a typo or an empty variable can point it anywhere.
Job scripts use the helper instead:

```bash
WRM=$HOME/.local/share/hportalc/bin/workdir_rm
"$WRM" "$WORKDIR/02_scaffold/tmp" "$WORKDIR/old_run"
```

It works out the job's project from `$PBS_JOBID` and the gate's ledger, not from
anything the script sets. Then, for every path, it:

- resolves the folders leading to it for real, so `..` and symlinked folders
  can't lead outside;
- refuses unless the result is strictly **inside** `projects/<project>/workdir/`.
  The workdir itself, another project's workdir, `data/` and everything else are
  refused;
- if the path is itself a symlink, removes only the link, never what it points
  to, even with a trailing `/`;
- refuses empty paths (an empty variable), `.`, `..` and `rm`-style options.

All paths are checked before anything is deleted, so one bad path means nothing
is removed. Paths that don't exist are skipped if they would be inside the
workdir, and refused if they would be outside it (an empty variable turning
`$WORKDIR/tmp` into `/tmp` is caught even when `/tmp` has no such file). The
workdir must be a real folder, not a symlink. Folders are removed recursively
without following symlinks inside them. Each deletion is logged to
`~/.agent_gate/workdir_rm.log`.

It only works inside a job submitted through the gate. Outside a job, or in a
job that isn't in the ledger, it refuses.

Limits: this protects against mistakes, not deliberate evasion. A script could
still delete files with Python, as before. `data/` stays safe because it's
read-only. And `workdir_rm` *can* wipe a project's whole workdir contents, so
copy out or protect results that matter once they're final.

## Why projects must be listed in the config

The per-project limit only works if an agent can't make up a new project when
it hits the limit. So the gate accepts only the projects you list in
`agent_gate.conf`. The agent can upload files to a new `projects/x/jobs/`, but
can't submit anything from there. Editing the config is something only you can do.

The overall number of busy projects is up to you. Each project can have up to
`MAX_ACTIVE_JOBS_PER_PROJECT` jobs at once, so three projects at the default of
5 could mean 15 jobs. If you'd like a backstop, set `MAX_ACTIVE_JOBS` to a total.

## Adding a project

1. **[HPC]** Add its name to `PROJECTS` in `~/.config/agent_gate/agent_gate.conf`:

   ```bash
   PROJECTS=(
       sampleA
       sampleB
   )
   ```

   Names are 1–40 characters of letters, digits, `_`, `.` and `-`. The gate
   creates `projects/<name>/jobs/`, `logs/` and `workdir/` the next time it runs.
   Re-running `~/hportalc/hpc/install.sh` creates them straight away.

2. **[HPC]** Put the inputs in `projects/<name>/data/` and make them read-only:

   ```bash
   ~/hportalc/hpc/protect_data.sh /path/to/agent_work/projects/sampleA/data
   ```

   That's a dry run. Add `--apply` once the list looks right. Protect `data/`
   (and any other folders you keep there), never the whole project folder:
   `protect_data.sh` works recursively, and `jobs/`, `logs/` and `workdir/` must
   stay writable.

3. **[PC]** Copy the config down again (setup.md, step 8). The hook doesn't use
   `PROJECTS`, but keeping the two copies identical avoids confusion.

4. **[PC]** In that session's project folder, set the project name in
   `CLAUDE.md` (the "This session" section from `local/claude/CLAUDE.md.example`).

## Running a session

With `Project: sampleA` in its `CLAUDE.md`, the agent works like this:

```bash
rsync -av hpc_jobs/agent_sampleA_yahs.sh hportalc:projects/sampleA/jobs/
```

```bash
ssh hportalc qsub projects/sampleA/jobs/agent_sampleA_yahs.sh
```

```bash
ssh hportalc jobs sampleA
```

```bash
ssh hportalc tail -n 50 projects/sampleA/logs/agent_sampleA_yahs.o29360001
```

```bash
rsync -av hportalc:projects/sampleA/workdir/01_genes/summary.tsv results/
```

## Upgrading from the single `jobs/` folder

Earlier versions used `$STAGE_DIR/jobs/` and `$STAGE_DIR/logs/`. After
updating:

- add `PROJECTS=(...)` and `MAX_ACTIVE_JOBS_PER_PROJECT=5` to your
  `agent_gate.conf`, and set `MAX_ACTIVE_JOBS=0` unless you want an overall
  cap. An old `MAX_ACTIVE_JOBS=5` still works, as an overall cap of 5;
- pull the repo on the HPC and re-run `~/hportalc/hpc/install.sh` to install
  the updated gate and `workdir_rm` and create `projects/<name>/{jobs,logs,workdir}/`;
- move any scripts you still need from `jobs/` into `projects/<name>/jobs/`,
  inputs into `projects/<name>/data/`, and any existing pipeline workdir into
  `projects/<name>/workdir/`. The old `jobs/` and `logs/` folders are no longer
  used; delete them when you no longer need the logs;
- update `.claude/settings.json` so `"Bash(ssh hportalc jobs:*)"` allows
  `ssh hportalc jobs <project>`, and update `CLAUDE.md` in each agent project
  from the new `CLAUDE.md.example`.
