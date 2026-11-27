#!/bin/bash -l
#PBS -N agent_CHANGE_ME
#PBS -l walltime=12:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
#PBS -P CHANGE_ME
#PBS -j oe

# Agent job template (hportalc).
#
# Policy enforced by the gate (see `ssh hpc-agent help` for current values):
#   - name must start with agent_
#   - walltime, mem and ncpus must be explicit and within limits
#   - output (-o/-e) defaults to ~/agent_jobs/logs/ when omitted; if set, it must be inside ~/agent_jobs/
#   - no recursive/forced rm, chmod/chown, find -delete, ssh/scp, or nested qsub
#   - no interactive (-I) or held (-h) jobs; chain jobs with: qsub -W depend=afterok:JOBID
#
# Resource notes for this HPC (from the human's template):
#   walltime limit 48h; ncpus <= ~20 queues fast, 24 is ok;
#   mem <= ~120-160G queues fast, 220G is ok.
#
# Why these resources: CHANGE_ME (one line on what this step needs)

set -euo pipefail

####

# Inputs (read-only; never write here)
UNITIGS=/scratch/<HPC_USER>/myproject/assembly/assembly.fasta

# Outputs: everything this job writes goes under WORKDIR
WORKDIR=/scratch/<HPC_USER>/myproject/workdir
STEPDIR="${WORKDIR}/CHANGE_ME_step"

####

mkdir -p "${STEPDIR}"
cd "${STEPDIR}"

echo "[$(date -Is)] job ${PBS_JOBID:-local} starting on $(hostname)"

# Run commands here

echo "[$(date -Is)] done"
