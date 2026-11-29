#!/bin/bash -l
#PBS -N agent_good
#PBS -l walltime=12:00:00
#PBS -l mem=8G
#PBS -l ncpus=4
#PBS -P PROJ01
#PBS -j oe
set -euo pipefail
# one line of real work
samtools view in.bam > out.sam
