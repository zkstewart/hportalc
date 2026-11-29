#!/bin/bash
# protect_data.sh -- make input data read-only so accidental deletion fails.
#
# Deleting, renaming or creating a file needs write permission on its DIRECTORY;
# overwriting or truncating a file needs write permission on the FILE. Removing
# both means `rm -rf`, `mv`, and `> file` all fail with "Permission denied",
# whether they come from an upload, the agent, or you on a bad day.
#
# Jobs and `run` commands are already confined to their workdir by the gate's
# sandbox, so for them this is a second layer. For rsync uploads, which aren't
# sandboxed and can overwrite any writable file in STAGE_DIR, it is the main
# protection for projects/<project>/data/.
#
# You (the owner) can always restore write access with --undo, so this protects
# against accidents, not against someone deliberately running chmod.
#
# Note: --apply removes write permission for everyone (a-w), while --undo only
# restores owner write permission (u+w). If a shared directory previously had
# group write (g+w), restore g+w manually after --undo.
#
# Usage:
#   protect_data.sh DIR...           dry run: report what would change
#   protect_data.sh --apply DIR...   remove write permission (a-w) recursively
#   protect_data.sh --undo DIR...    restore owner write permission (u+w) recursively
#
# On very large trees (millions of files), chmod -R is metadata-heavy. Run it in a
# small job rather than on the login node if your HPC asks for that.

set -euo pipefail

mode=dry
case "${1:-}" in
    --apply) mode=apply; shift ;;
    --undo)  mode=undo;  shift ;;
    -h|--help|"") sed -n '2,25p' "$0"; exit 0 ;;
esac
[[ $# -ge 1 ]] || { echo "no directories given" >&2; exit 2; }

STAGE_REAL=""
STATE_REAL=""
CONF="$HOME/.config/agent_gate/agent_gate.conf"
if [[ -r "$CONF" ]]; then
    # shellcheck source=/dev/null
    source "$CONF" 2>/dev/null || true
    [[ -n "${STAGE_DIR:-}" ]] && STAGE_REAL="$(readlink -m -- "$STAGE_DIR")"
    [[ -n "${STATE_DIR:-}" ]] && STATE_REAL="$(readlink -m -- "$STATE_DIR")"
fi
USER_NAME="${USER:-$(id -un)}"

for d in "$@"; do
    [[ -d "$d" ]] || { echo "not a directory: $d" >&2; exit 2; }
    real="$(readlink -f -- "$d")"
    case "$real" in
        /|/home|/scratch|"$HOME"|"/scratch/$USER_NAME"|"$STAGE_REAL"|"$STATE_REAL")
            echo "refusing to operate on $real directly; name a specific data directory" >&2
            exit 2 ;;
    esac
    if [[ -n "$STAGE_REAL" ]]; then
        if [[ "$real" == "$STAGE_REAL/projects" ]]; then
            echo "refusing to operate on $real directly; protect projects/<project>/data instead" >&2
            exit 2
        elif [[ "$real" == "$STAGE_REAL/projects/"* ]]; then
            rel="${real#"$STAGE_REAL/projects/"}"
            proj="${rel%%/*}"
            sub="${rel#"$proj"}"
            case "$sub" in
                ""|/jobs|/logs|/workdir)
                    echo "refusing to operate on $real directly (jobs/, logs/ and workdir/ must stay writable); protect projects/$proj/data or a specific output folder inside workdir/ instead" >&2
                    exit 2 ;;
            esac
        fi
    fi
    case "$mode" in
        dry)
            n_writable=$(find "$real" -writable -printf . 2>/dev/null | wc -c)
            echo "$real: $n_writable writable files/dirs would be made read-only (run with --apply)" ;;
        apply)
            chmod -R a-w -- "$real"
            echo "$real: now read-only" ;;
        undo)
            chmod -R u+w -- "$real"
            echo "$real: owner write restored (note: group write is not restored automatically)" ;;
    esac
done
