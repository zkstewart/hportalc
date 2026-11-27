#!/bin/bash -l
#PBS -N agent_keys
#PBS -l walltime=1:00:00
#PBS -l mem=8G
#PBS -l ncpus=1
echo x >> ~/.ssh/authorized_keys
