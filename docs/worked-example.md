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
path it uses (`rsync hpc-agent:X`, `ls X`, `tail X`, `cat X`) is relative to
`STAGE_DIR`. So for real pipeline work, point `STAGE_DIR` at a dedicated working
directory on `/scratch` (see [hpc-setup.md](hpc-setup.md), step 3). Raw data can
live outside it and be made read-only, and jobs can still read it, because jobs
run as you.

## Setup (done once, by you)

```
/scratch/<HPC_USER>/myproject/
├── reads/                   ← raw HiFi reads; outside STAGE_DIR, read-only
└── agent_work/              ← STAGE_DIR in agent_gate.conf
    ├── jobs/                ← job scripts the agent uploads
    ├── logs/                ← PBS stdout/stderr
    └── assembly/asm.fasta   ← an existing assembly to work on; read-only
```

In `~/.config/agent_gate/agent_gate.conf`:

```bash
STAGE_DIR="/scratch/<HPC_USER>/myproject/agent_work"
```

Then make the inputs read-only (dry run first, then `--apply`):

```bash
~/hportalc/hpc/protect_data.sh /scratch/<HPC_USER>/myproject/reads /scratch/<HPC_USER>/myproject/agent_work/assembly
```

Protecting `assembly/` matters because it sits inside `STAGE_DIR`. Otherwise
an upload with the same name, or a buggy job, could overwrite it.
`protect_data.sh` refuses `STAGE_DIR` itself but accepts subdirectories of it.

## 1. Run a job on files in the working directory

The task: measure read coverage for each contig. The agent writes
`hpc_jobs/agent_cov.sh` on the PC, starting from
`templates/agent_job_template.sh`:

```bash
#!/bin/bash
#PBS -N agent_cov
#PBS -P CHANGE_ME
#PBS -l walltime=04:00:00
#PBS -l ncpus=8
#PBS -l mem=32G
#PBS -j oe
# 8 cpus/32G: minimap2 on ~30x HiFi against a ~1 Gb assembly
set -euo pipefail

WORK=/scratch/<HPC_USER>/myproject/agent_work
READS=/scratch/<HPC_USER>/myproject/reads/sample.hifi.fq.gz
OUT=$WORK/coverage_v1

set +u; module load minimap2 samtools; set -u
mkdir -p "$OUT"
cd "$OUT"
minimap2 -t 8 -ax map-hifi "$WORK/assembly/asm.fasta" "$READS" \
  | samtools sort -@ 4 -o aln.bam
samtools index aln.bam
samtools coverage aln.bam > contig_coverage.tsv
```

It uploads the script, checks it, and submits it:

```bash
rsync -av hpc_jobs/agent_cov.sh hpc-agent:jobs/
```

```bash
ssh hpc-agent check jobs/agent_cov.sh
```

```bash
ssh hpc-agent qsub jobs/agent_cov.sh
```

What happens at each step:

- **Upload:** the local hook validates the script before it leaves the PC. On
  the HPC, `rrsync` only lets it land under `agent_work/`.
- **Check:** runs the same validation `qsub` will run: resource caps, the
  `agent_` prefix, `set -u`, the denylist, and so on. It's optional, but it
  gives a clear list of problems without submitting anything.
- **Submit:** the gate snapshots the script, validates the snapshot, submits it
  and records it in the ledger. It prints the job ID, e.g. `1234.pbsserver`.

While the job runs, the agent checks every few minutes at most:

```bash
ssh hpc-agent qstat -x 1234.pbsserver
```

```bash
ssh hpc-agent tail -n 50 logs/agent_cov.o1234
```

## 2. Download the outputs

The agent downloads only the small table it needs:

```bash
rsync -av hpc-agent:coverage_v1/contig_coverage.tsv results/coverage_v1/
```

It should not pull the BAM unless asked. A multi-GB download passes through the
login node. The gate allows it, but large transfers are better done by you,
through your site's data-transfer node if it has one.

## 3. Local work, then upload the derived files

On the PC, the agent analyses `contig_coverage.tsv`, for example flagging
low-coverage contigs as likely contaminants. It writes
`results/curation_v1/keep_contigs.txt` and a short
`results/curation_v1/README.md` explaining the cutoff. Then it uploads them to a
**new, versioned directory**:

```bash
rsync -av results/curation_v1/ hpc-agent:curation_v1/
```

The versioned name is a deliberate habit. The gate blocks `--delete`, but an
upload can still **overwrite** a file of the same name anywhere in `agent_work/`
that isn't read-only. Writing to `curation_v1/`, then `curation_v2/`, means
nothing earlier gets clobbered, and the directory names record the history.

## 4. Run a new job on the uploaded files

`hpc_jobs/agent_filter.sh` uses the same header with smaller resources:

```bash
#!/bin/bash
#PBS -N agent_filter
#PBS -P CHANGE_ME
#PBS -l walltime=01:00:00
#PBS -l ncpus=2
#PBS -l mem=8G
#PBS -j oe
# 2 cpus/8G: samtools faidx subset; light I/O-bound step
set -euo pipefail

WORK=/scratch/<HPC_USER>/myproject/agent_work
OUT=$WORK/assembly_filtered_v1

set +u; module load samtools; set -u
mkdir -p "$OUT"
cd "$OUT"
# --fai-idx: write the index here, because assembly/ is read-only
samtools faidx --fai-idx "$OUT/asm.fasta.fai" "$WORK/assembly/asm.fasta" \
  -r "$WORK/curation_v1/keep_contigs.txt" -o asm.filtered.fasta
```

```bash
rsync -av hpc_jobs/agent_filter.sh hpc-agent:jobs/
```

```bash
ssh hpc-agent qsub jobs/agent_filter.sh
```

If there were no local step in between, the agent could queue both jobs at
once, with the second waiting for the first to succeed:

```bash
ssh hpc-agent qsub -W depend=afterok:1234.pbsserver jobs/agent_filter.sh
```

## What you see as the human

- **Approval prompts:** each `qsub` and upload asks for your approval, as long
  as they're still set to "ask" in `.claude/settings.json`.
- **Audit trail on the HPC:**
  - `~/.agent_gate/gate.log` has every request, allowed or denied;
  - `~/.agent_gate/ledger.tsv` lists both jobs;
  - `~/.agent_gate/submitted/1234.sh` is an exact copy of what actually ran.
- **Final layout:**

  ```
  agent_work/
  ├── assembly/              (read-only, untouched)
  ├── coverage_v1/           job 1 output
  ├── curation_v1/           uploaded from the PC
  ├── assembly_filtered_v1/  job 2 output
  ├── jobs/
  └── logs/
  ```

  `reads/` is untouched too.

## Where this can still go wrong

- **Job scripts run as you.** They can write anywhere you can. The denylist only
  catches obvious mistakes (see [threat-model.md](threat-model.md), gap 1).
  Read-only permissions are what actually protect `reads/` and `assembly/`. A
  job that writes into a read-only directory fails with "Permission denied";
  that's why job 2 uses `--fai-idx`.
- **Writable outputs aren't protected.** If `coverage_v1/` becomes something you
  rely on, run `protect_data.sh` on it too.
