#!/bin/bash
# install.sh -- install the agent gate into your HPC account (run this ON the HPC, as yourself).
#
# What it does (nothing else):
#   * copies hpc/bin/*.sh to ~/.local/share/agent_gate/bin/ (old copies kept as *.~N~ backups)
#   * creates ~/.config/agent_gate/agent_gate.conf from the example, ONLY if it does not exist
#   * creates the staging dir (~/agent_jobs/{jobs,logs}) and state dir (~/.agent_gate), mode 700
#   * prints the authorized_keys line for you to add by hand
#
# It never edits ~/.ssh/authorized_keys and never touches your data.
#
# Usage: hpc/install.sh [--dry-run]

set -euo pipefail

DRY=0
[[ "${1:-}" == --dry-run ]] && DRY=1

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
BIN_DST="$HOME/.local/share/agent_gate/bin"
CONF_DIR="$HOME/.config/agent_gate"
CONF="$CONF_DIR/agent_gate.conf"

run() { echo "+ $*"; (( DRY )) || "$@"; }

echo "Installing agent gate for $(id -un) (HOME=$HOME)"
(( DRY )) && echo "(dry run: no changes will be made)"

run mkdir -p "$BIN_DST" "$CONF_DIR"
run chmod 700 "$CONF_DIR"
for f in agent_gate.sh check_job_script.sh; do
    run install -m 700 --backup=numbered "$REPO/hpc/bin/$f" "$BIN_DST/$f"
done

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
run mkdir -p "$STAGE_DIR/jobs" "$STAGE_DIR/logs" "$STATE_DIR/submitted"
run chmod 700 "$STAGE_DIR" "$STATE_DIR"

echo
echo "Checking tools from a NON-login shell (this is the environment forced commands get):"
env -i HOME="$HOME" PATH="/usr/bin:/bin" bash -c '
    source "$HOME/.config/agent_gate/agent_gate.conf" 2>/dev/null || exit 0
    for t in "$QSUB" "$QSTAT" "$QDEL" "$QSELECT" "$RRSYNC" sha256sum readlink; do
        if p=$(command -v "$t"); then echo "  ok       $t -> $p"; else echo "  MISSING  $t  (set an absolute path in agent_gate.conf)"; fi
    done'

cat <<EOF

Next steps (by hand):

1. Add this line to ~/.ssh/authorized_keys on the HPC, replacing the key with the
   contents of the agent's PUBLIC key (id_ed25519_hportalc_agent.pub). Keep it on one line:

   command="$BIN_DST/agent_gate.sh",restrict ssh-ed25519 AAAA...REPLACE... hportalc-agent

   Optionally restrict where it can connect from by adding  from="YOUR.PUBLIC.IP"  before command=.

2. Review $CONF (limits, READ_ROOTS, absolute PBS paths if any were MISSING above).

3. Protect your input data:  $REPO/hpc/protect_data.sh DIR...   (dry run by default)

4. From your PC, run:  ssh hpc-agent help
EOF
