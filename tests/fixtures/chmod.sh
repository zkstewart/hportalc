#!/bin/bash -l
#PBS -N agent_chmod
#PBS -l walltime=1:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
chmod -R u+w /scratch/data
