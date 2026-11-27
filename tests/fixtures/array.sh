#!/bin/bash -l
#PBS -N agent_array
#PBS -l walltime=1:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
#PBS -J 1-10
echo $PBS_ARRAY_INDEX
