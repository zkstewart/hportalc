#!/bin/bash -l
#PBS -N agent_nested
#PBS -l walltime=1:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
qsub next.sh
