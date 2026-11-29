# Projects: layout and running several sessions at once

Every agent session works on one **project**, such as one sample. A project
gives that session its own folder for job scripts and logs, and its own job
limit. Several sessions can then run side by side without overwriting each
other's scripts or competing for one shared job allowance.

## The layout

Everything sits inside `STAGE_DIR`:

```
$STAGE_DIR/
├── data/                          ← convention: inputs and pipeline outputs
│   ├── sampleA/
│   │   ├── hic/                   (read-only)
│   │   ├── hifiasm/               (read-only)
│   │   ├── nanopore/              (read-only)
│   │   ├── relative_reference/    (read-only)
│   │   └── pipeline_workdir/      ← jobs write their outputs here
│   └── sampleB/
│       └── ...
└── projects/                      ← enforced by the gate
    ├── sampleA/
    │   ├── jobs/                  ← this session's job scripts
    │   └── logs/                  ← PBS stdout/stderr for those jobs
    └── sampleB/
        ├── jobs/
        └── logs/
```

What the gate **enforces**:

- `qsub` and `check` only accept scripts under `projects/<project>/jobs/`, and
  only for projects listed in `PROJECTS` in `agent_gate.conf`.
- Jobs are submitted from `projects/<project>/logs/`, so PBS writes their output
  there unless the script sets `-o`/`-e`.
- At most `MAX_ACTIVE_JOBS_PER_PROJECT` queued or running jobs per project
  (default 5). An optional overall cap, `MAX_ACTIVE_JOBS`, applies across all
  projects (default 0, meaning no overall cap).
- `ssh hportalc jobs <project>` lists that project's jobs.

What is **convention** (the agent follows it because its `CLAUDE.md` says so):

- inputs live in `data/<project>/` and are read-only;
- jobs write their outputs to a work directory such as `data/<project>/pipeline_workdir/`;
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
   creates `projects/<name>/jobs/` and `logs/` the next time it runs.
   Re-running `~/hportalc/hpc/install.sh` creates them straight away.

2. **[HPC]** Put the inputs in `data/<name>/`, create the pipeline's work
   directory, and make the inputs read-only. Protect each input folder rather
   than `data/<name>/` as a whole: `protect_data.sh` works recursively, so
   protecting the parent would make the work directory read-only too.

   ```bash
   mkdir -p /path/to/agent_work/data/sampleA/pipeline_workdir
   ```

   ```bash
   ~/hportalc/hpc/protect_data.sh /path/to/agent_work/data/sampleA/{hic,hifiasm,nanopore,relative_reference}
   ```

   That's a dry run. Add `--apply` once the list looks right.

3. **[PC]** Copy the config down again (setup.md, step 8). The hook doesn't use
   `PROJECTS`, but keeping the two copies identical avoids confusion.

4. **[PC]** In that session's project folder, set the project name in
   `CLAUDE.md` (the `Project:` line from `local/claude/CLAUDE.md.example`).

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
rsync -av hportalc:data/sampleA/pipeline_workdir/01_genes/summary.tsv results/
```

## Upgrading from the single `jobs/` folder

Earlier versions used `$STAGE_DIR/jobs/` and `$STAGE_DIR/logs/`. After
updating:

- add `PROJECTS=(...)` and `MAX_ACTIVE_JOBS_PER_PROJECT=5` to your
  `agent_gate.conf`, and set `MAX_ACTIVE_JOBS=0` unless you want an overall
  cap. An old `MAX_ACTIVE_JOBS=5` still works, as an overall cap of 5;
- move any scripts you still need from `jobs/` into `projects/<name>/jobs/`.
  The old `jobs/` and `logs/` folders are no longer used; delete them when
  you no longer need the logs;
- update `CLAUDE.md` in each agent project from the new `CLAUDE.md.example`.
