# Worked example: a two-job round trip

This walks through one complete cycle, with the exact commands the agent runs:

1. run a job on files in the working directory,
2. download its outputs to the PC,
3. do some work locally and upload the derived files,
4. run a second job on the uploaded files.

The tools (`minimap2`, `samtools`) and resources are illustrative. The shape of
the workflow is what matters.

## The one rule that shapes everything

**The agent can only transfer files to and from `STAGE_DIR`.** Every relative
path it uses (`rsync hportalc:X`, `ls X`, `tail X`, `cat X`) is relative to
`STAGE_DIR`. So for real pipeline work, point `STAGE_DIR` at a dedicated working
directory on `/scratch` (see [setup.md](setup.md), step 5), and lay it out by
project as in [projects.md](projects.md).

## Setup (done once, by you)

This example uses one project, `sampleA`:

```
/scratch/<HPC_USER>/agent_work/          ← STAGE_DIR in agent_gate.conf
└── projects/sampleA/
    ├── jobs/                            ← job scripts the agent uploads
    ├── logs/                            ← PBS stdout/stderr
    ├── workdir/                         ← jobs write their outputs here
    └── data/
        ├── reads/sample.hifi.fq.gz      ← raw HiFi reads; read-only
        └── assembly/asm.fasta           ← an existing assembly; read-only
```

In `~/.config/agent_gate/agent_gate.conf`:

```bash
STAGE_DIR="/scratch/<HPC_USER>/agent_work"
PROJECTS=(sampleA)
```

The gate creates `projects/sampleA/jobs/`, `logs/` and `workdir/` itself. Put
the inputs in `data/`, then make them read-only (dry run first, then `--apply`):

```bash
~/hportalc/hpc/protect_data.sh /scratch/<HPC_USER>/agent_work/projects/sampleA/data
```

Protecting the inputs matters because they sit inside `STAGE_DIR`. Jobs can't
write there (the sandbox confines them to `workdir/`), but an upload with the
same name could overwrite them. Protect
`data/`, not the whole project folder, or `workdir/` would become read-only too.

In the agent's `CLAUDE.md` (Claude Code) or `AGENTS.md` (Antigravity), the
"This session" section says `Project: sampleA` and gives the stage directory.

## 1. Run a job on files in the working directory

The task: measure read coverage for each contig. The agent writes
`hpc_jobs/agent_sampleA_cov.sh` on the PC, starting from
`templates/agent_job_template.sh`:

```bash
#!/bin/bash
#PBS -N agent_sampleA_cov
#PBS -P CHANGE_ME
#PBS -l walltime=04:00:00
#PBS -l ncpus=8
#PBS -l mem=32G
#PBS -j oe
# 8 cpus/32G: minimap2 on ~30x HiFi against a ~1 Gb assembly
set -euo pipefail

PROJ=/scratch/<HPC_USER>/agent_work/projects/sampleA
DATA=$PROJ/data
OUT=$PROJ/workdir/coverage_v1

set +u; module load minimap2 samtools; set -u
mkdir -p "$OUT"
cd "$OUT"
minimap2 -t 8 -ax map-hifi "$DATA/assembly/asm.fasta" "$DATA/reads/sample.hifi.fq.gz" \
  | samtools sort -@ 4 -o aln.bam
samtools index aln.bam
samtools coverage aln.bam > contig_coverage.tsv
```

It uploads the script, checks it, and submits it:

```bash
rsync -av hpc_jobs/agent_sampleA_cov.sh hportalc:projects/sampleA/jobs/
```

```bash
ssh hportalc check projects/sampleA/jobs/agent_sampleA_cov.sh
```

```bash
ssh hportalc qsub projects/sampleA/jobs/agent_sampleA_cov.sh
```

What happens at each step:

- **Upload:** the local hook validates the script before it leaves the PC. On
  the HPC, `rrsync` only lets it land under `agent_work/`.
- **Check:** runs the same validation `qsub` will run: resource caps, the
  `agent_` prefix, `set -u`, no `-o`/`-e`, and so on. It's optional, but it
  gives a clear list of problems without submitting anything.
- **Submit:** the gate checks that `sampleA` is a listed project with fewer than
  `MAX_ACTIVE_JOBS_PER_PROJECT` jobs running. Then it snapshots the script,
  validates the snapshot, stores a read-only copy, and submits a wrapper that
  runs that copy inside the sandbox, from `projects/sampleA/logs/`. It records
  the job in the ledger and prints its ID, e.g. `1234.pbsserver`.

While the job runs, the agent checks every few minutes at most:

```bash
ssh hportalc qstat -x 1234.pbsserver
```

```bash
ssh hportalc tail -n 50 projects/sampleA/logs/agent_sampleA_cov.o1234
```

## 2. Download the outputs

The agent downloads only the small table it needs:

```bash
rsync -av hportalc:projects/sampleA/workdir/coverage_v1/contig_coverage.tsv results/coverage_v1/
```

It should not pull the BAM unless asked. A multi-GB download passes through the
login node. The gate allows it, but large transfers are better done by you,
through your site's data-transfer node if it has one.

## 3. Local work, then upload the derived files

On the PC, the agent analyses `contig_coverage.tsv`, for example flagging
low-coverage contigs as likely contaminants. It writes
`results/curation_v1/keep_contigs.txt` and a short
`results/curation_v1/README.md` explaining the cutoff. Then it uploads them to a
**new, versioned directory** in the project's workdir:

```bash
rsync -av results/curation_v1/ hportalc:projects/sampleA/workdir/curation_v1/
```

The versioned name is a deliberate habit. The gate blocks `--delete`, but an
upload can still **overwrite** a file of the same name anywhere in `agent_work/`
that isn't read-only. Writing to `curation_v1/`, then `curation_v2/`, means
nothing earlier gets clobbered, and the directory names record the history.

## 4. Run a new job on the uploaded files

`hpc_jobs/agent_sampleA_filter.sh` uses the same header with smaller resources:

```bash
#!/bin/bash
#PBS -N agent_sampleA_filter
#PBS -P CHANGE_ME
#PBS -l walltime=01:00:00
#PBS -l ncpus=2
#PBS -l mem=8G
#PBS -j oe
# 2 cpus/8G: samtools faidx subset; light I/O-bound step
set -euo pipefail

PROJ=/scratch/<HPC_USER>/agent_work/projects/sampleA
DATA=$PROJ/data
OUT=$PROJ/workdir/assembly_filtered_v1

set +u; module load samtools; set -u
mkdir -p "$OUT"
cd "$OUT"
# --fai-idx: write the index here, because assembly/ is read-only
samtools faidx --fai-idx "$OUT/asm.fasta.fai" "$DATA/assembly/asm.fasta" \
  -r "$PROJ/workdir/curation_v1/keep_contigs.txt" -o asm.filtered.fasta
```

```bash
rsync -av hpc_jobs/agent_sampleA_filter.sh hportalc:projects/sampleA/jobs/
```

```bash
ssh hportalc qsub projects/sampleA/jobs/agent_sampleA_filter.sh
```

If there were no local step in between, the agent could queue both jobs at
once, with the second waiting for the first to succeed:

```bash
ssh hportalc qsub -W depend=afterok:1234.pbsserver projects/sampleA/jobs/agent_sampleA_filter.sh
```

## What you see as the human

- **Approval prompts:** each `qsub` and upload asks for your approval, as long
  as they're still set to "ask" in `.claude/settings.json` (Claude Code) or
  `hpc_guard_agy.json` (Antigravity).
- **Audit trail on the HPC:**
  - `~/.agent_gate/gate.log` has every request, allowed or denied;
  - `~/.agent_gate/ledger.tsv` lists both jobs, and `ssh hportalc jobs sampleA`
    shows them by project;
  - `~/.agent_gate/submitted/1234.pbsserver.sh` is an exact copy of the script,
    `1234.pbsserver.wrapper.sh` the sandbox wrapper PBS ran, and
    `~/.agent_gate/scripts/<sha256>.sh` the read-only copy it executed.
- **Final layout:**

  ```
  agent_work/
  └── projects/sampleA/
      ├── jobs/                   both job scripts
      ├── logs/                   both jobs' output
      ├── workdir/
      │   ├── coverage_v1/            job 1 output
      │   ├── curation_v1/            uploaded from the PC
      │   └── assembly_filtered_v1/   job 2 output
      └── data/
          ├── reads/              (read-only, untouched)
          └── assembly/           (read-only, untouched)
  ```

## Where this can still go wrong

- **Jobs can write only inside the workdir.** The sandbox refuses every write
  elsewhere, including next to an input: that's why job 2 uses `--fai-idx`
  ([sandbox.md](sandbox.md)). Uploads aren't sandboxed, so read-only
  permissions are still what protects `data/` from an upload that reuses a name.
- **The workdir itself isn't protected.** Jobs can overwrite or delete anything
  in it. If `coverage_v1/` becomes something you rely on, copy it out or run
  `protect_data.sh` on it.
