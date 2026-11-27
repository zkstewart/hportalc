#!/bin/bash -l
#PBS -N agent_good
#PBS -l walltime=12:00:00
#PBS -l mem=8G
#PBS -l ncpus=4
#PBS -P CHANGE_ME
#PBS -j oe
set -euo pipefail
# comments may say rm -rf safely
rm tmp.txt
samtools view in.bam > out.sam
