#!/bin/bash -l
#PBS -N agent_CHANGE_ME_PROJECT_step
#PBS -l walltime=12:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
#PBS -P CHANGE_ME
#PBS -j oe

# Agent job template (hportalc).
#
# Policy enforced by the gate (see `ssh hportalc help` for current values):
#   - name must start with agent_
#   - walltime, mem and ncpus must be explicit and within limits
#   - no #PBS -o/-e: output always goes to $STAGE_DIR/projects/<project>/logs/
#   - `set -u` (or `set -euo pipefail`) is required; around conda activate / module load,
#     you can temporarily bracket with `set +u` ... `set -u`
#   - the job runs sandboxed: it can write only under projects/<project>/workdir/ and
#     $TMPDIR/$PBS_JOBFS (rm -rf is fine there), read only the configured read roots,
#     and reach only http/https; anything else fails with "Permission denied"
#   - no interactive (-I), held (-h), custom shell (-S), or disallowed #PBS options
#   - note: qsub runs from projects/<project>/logs/, so always `cd` to your explicit STEPDIR (do not rely on $PBS_O_WORKDIR)
#
# Resource notes for this HPC (example values; replace with your cluster's guidance):
#   walltime limit 48h; ncpus <= ~20 queues fast, 24 is ok;
#   mem <= ~120-160G queues fast, 220G is ok.
#
# Why these resources: CHANGE_ME (one line on what this step needs)

set -euo pipefail

####

# The gate's STAGE_DIR and this session's project (see docs/projects.md)
STAGE=/scratch/CHANGE_ME_USER/agent_work
PROJECT=CHANGE_ME_PROJECT

PROJ="${STAGE}/projects/${PROJECT}"

# Inputs (read-only; never write here)
INPUT="${PROJ}/data/CHANGE_ME.fasta"

# Outputs: everything this job writes goes under WORKDIR
WORKDIR="${PROJ}/workdir"
STEPDIR="${WORKDIR}/CHANGE_ME_step"

####

mkdir -p "${STEPDIR}"
cd "${STEPDIR}"

echo "[$(date -Is)] job ${PBS_JOBID:-local} starting on $(hostname)"

# Run commands here

echo "[$(date -Is)] done"
