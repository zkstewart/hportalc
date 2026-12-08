# Projects: layout and running several sessions at once

Every agent session works on one **project**, such as one sample. A project
gives that session its own folder for job scripts, logs and outputs, its own job
limit, and the one place where its jobs may write. Several sessions can
then run side by side without overwriting each other's scripts or competing for
one shared job allowance.

## The layout

Everything sits inside `STAGE_DIR`:

```
$STAGE_DIR/projects/
├── sampleA/
│   ├── jobs/           ← this session's job scripts               (created by the gate)
│   ├── logs/           ← PBS stdout/stderr for those jobs          (created by the gate)
│   ├── workdir/        ← job outputs; the only place jobs can write (created by the gate)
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
  there. `#PBS -o`/`-e` are rejected, because PBS writes those files outside the sandbox.
- At most `MAX_ACTIVE_JOBS_PER_PROJECT` queued or running jobs per project
  (default 5). An optional overall cap, `MAX_ACTIVE_JOBS`, applies across all
  projects (default 0, meaning no overall cap).
- Every job, and every `run` command, can write only inside its own
  `projects/<project>/workdir/`, enforced by the kernel ([sandbox.md](sandbox.md)).
  `rm -rf` is fine in job scripts; `jobs/`, `logs/`, `data/` and other projects
  are out of reach of any job.
- `ssh hportalc jobs <project>` lists that project's jobs.

What is **convention** (the agent follows it because its `CLAUDE.md` / `AGENTS.md` says so):

- inputs live in `projects/<project>/data/` and are read-only;
- job names include the project: `#PBS -N agent_<project>_<step>`. Then
  `qstat` shows which project each job belongs to, and log files are easy to match up;
- a session only cancels (`qdel`) its own project's jobs.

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
   `CLAUDE.md` (Claude Code) or `AGENTS.md` (Antigravity) — the "This session"
   section from `local/claude/CLAUDE.md.example`.

## Running a session

With `Project: sampleA` in its `CLAUDE.md` / `AGENTS.md`, the agent works like this:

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
