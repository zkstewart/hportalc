#!/bin/bash
# install.sh -- install the agent gate into your HPC account (run this ON the HPC, as yourself).
#
# What it does (nothing else):
#   * copies agent_gate.sh, check_job_script.sh and sandbox_exec to ~/.local/share/agent_gate/bin/ and workdir_rm to
#     ~/.local/share/hportalc/bin/ (old copies kept as *.~N~ backups)
#   * creates ~/.config/agent_gate/agent_gate.conf from the example, ONLY if it does not exist
#   * creates the staging dir (~/agent_jobs, with projects/<name>/{jobs,logs,workdir} for each
#     project in PROJECTS) and state dir (~/.agent_gate)
#   * prints the authorized_keys line for you to add by hand
#
# It never edits ~/.ssh/authorized_keys and never touches your data.
#
# Usage: hpc/install.sh [--dry-run]

set -euo pipefail

usage() { echo "usage: $(basename "$0") [--dry-run]" >&2; exit 2; }

DRY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage ;;
    esac
done

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
BIN_DST="$HOME/.local/share/agent_gate/bin"
CONF_DIR="$HOME/.config/agent_gate"
CONF="$CONF_DIR/agent_gate.conf"

run() { echo "+ $*"; (( DRY )) || "$@"; }

echo "Installing agent gate for $(id -un) (HOME=$HOME)"
(( DRY )) && echo "(dry run: no changes will be made)"

run mkdir -p "$BIN_DST" "$CONF_DIR"
run chmod 700 "$CONF_DIR"
for f in agent_gate.sh check_job_script.sh sandbox_exec; do
    run install -m 700 --backup=numbered "$REPO/hpc/bin/$f" "$BIN_DST/$f"
done
# Jobs call workdir_rm, and job scripts may not mention "agent_gate" (denylist),
# so it lives in its own folder.
HELPER_DST="$HOME/.local/share/hportalc/bin"
run mkdir -p "$HELPER_DST"
run install -m 700 --backup=numbered "$REPO/hpc/bin/workdir_rm" "$HELPER_DST/workdir_rm"

if [[ -e "$CONF" ]]; then
    echo "Config exists, leaving it alone: $CONF"
    echo "  (compare with $REPO/config/agent_gate.conf.example for new settings)"
else
    echo "+ create $CONF"
    if (( ! DRY )); then
        sed "s|__HPC_HOME__|$HOME|g" "$REPO/config/agent_gate.conf.example" > "$CONF"
        chmod 600 "$CONF"
    fi
fi

# Create the directories named in the config (fall back to defaults in a dry run).
if [[ -r "$CONF" ]]; then
    # shellcheck source=/dev/null
    source "$CONF"
fi
STAGE_DIR="${STAGE_DIR:-$HOME/agent_jobs}"
STATE_DIR="${STATE_DIR:-$HOME/.agent_gate}"
stage_existed=0
[[ -d "$STAGE_DIR" ]] && stage_existed=1
run mkdir -p "$STAGE_DIR/projects" "$STATE_DIR/submitted"
declare -p PROJECTS >/dev/null 2>&1 || PROJECTS=()
PROJECT_NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]{0,39}$'
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    if ! [[ "$p" =~ $PROJECT_NAME_RE ]]; then
        echo "install.sh: invalid project name '$p' in $CONF (must be 1-40 chars of [A-Za-z0-9_.-], starting with a letter or digit)" >&2
        exit 2
    fi
done
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    run mkdir -p "$STAGE_DIR/projects/$p/jobs" "$STAGE_DIR/projects/$p/logs" "$STAGE_DIR/projects/$p/workdir"
done
(( ${#PROJECTS[@]} )) || echo "No PROJECTS listed in $CONF yet: add one per agent session before submitting jobs."
run chmod 700 "$STATE_DIR"
if (( ! stage_existed )); then
    run chmod 700 "$STAGE_DIR"
else
    echo "Existing STAGE_DIR kept with current permissions: $STAGE_DIR"
fi

echo
echo "Checking tools from a NON-login shell (this is the environment forced commands get):"
CHECK_CONF="$CONF"
[[ -r "$CHECK_CONF" ]] || CHECK_CONF="$REPO/config/agent_gate.conf.example"
env -i HOME="$HOME" PATH="/usr/local/bin:/usr/bin:/bin" CHECK_CONF="$CHECK_CONF" bash -c '
    source "$CHECK_CONF" 2>/dev/null || exit 0
    for t in "$QSUB" "$QSTAT" "$QDEL" "$QSELECT" "$RRSYNC" sha256sum readlink flock timeout nice; do
        if p=$(command -v "$t"); then echo "  ok       $t -> $p"; else echo "  MISSING  $t  (set an absolute path in agent_gate.conf)"; fi
    done'

echo
echo "Sandbox (Landlock) on THIS machine:"
SB_PY="${SANDBOX_PYTHON:-/usr/bin/python3}"
if [[ -x "$SB_PY" ]]; then
    abi="$("$SB_PY" -I "$REPO/hpc/bin/sandbox_exec" --abi 2>/dev/null || echo 0)"
    if (( abi >= ${SANDBOX_MIN_ABI:-4} )); then
        echo "  ok       Landlock ABI $abi (need >= ${SANDBOX_MIN_ABI:-4})"
    else
        echo "  MISSING  Landlock ABI is ${abi:-0}, need >= ${SANDBOX_MIN_ABI:-4}: with SANDBOX=1, 'run' will refuse here."
    fi
    echo "  Compute nodes may differ: check there with a job running '$SB_PY -I ~/.local/share/agent_gate/bin/sandbox_exec --abi'."
else
    echo "  MISSING  $SB_PY (set SANDBOX_PYTHON in agent_gate.conf to a Python >= 3.6)"
fi

cat <<EOF

Next steps (by hand):

1. Add this line to ~/.ssh/authorized_keys on the HPC, replacing the key with the
   contents of the agent's PUBLIC key (id_ed25519_hportalc_agent.pub). Keep it on one line:

   command="$BIN_DST/agent_gate.sh",restrict ssh-ed25519 AAAA...REPLACE... hportalc-agent

   Optionally restrict where it can connect from by adding  from="YOUR.PUBLIC.IP"  before command=.

2. Review $CONF (PROJECTS, limits, READ_ROOTS, absolute PBS paths if any were MISSING above).

3. Protect your input data:  $REPO/hpc/protect_data.sh DIR...   (dry run by default)

4. From your PC, run:  ssh hportalc help
EOF
