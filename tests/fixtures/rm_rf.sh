#!/bin/bash -l
#PBS -N agent_rm
#PBS -l walltime=1:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
rm -rf "$WORKDIR/"
