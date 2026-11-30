#!/bin/bash
# agent_gate.sh -- the only program the agent's SSH key is allowed to run.
#
# Installed on the HPC and referenced from ~/.ssh/authorized_keys:
#
#   command="/home/USER/.local/share/agent_gate/bin/agent_gate.sh",restrict ssh-ed25519 AAAA... hportalc-agent
#
# sshd ignores whatever command the client asked for, runs this script instead,
# and puts the requested command in $SSH_ORIGINAL_COMMAND. This script splits it
# into words (it never passes it to a shell), checks it against an allowlist and
# either runs one specific program or refuses.
#
# Every job and every `run` command is started under sandbox_exec (Linux
# Landlock): it can write only inside its project's workdir/, read only the
# configured folders, and open TCP connections only to the allowed ports.
# See docs/sandbox.md.
#
# Run `ssh hportalc help` to see the allowed commands.

set -uo pipefail
umask 077

# The config path is fixed (based on $HOME, which sshd sets from the passwd entry);
# the client cannot change it.
CONF="$HOME/.config/agent_gate/agent_gate.conf"
SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CHECKER="$SELF_DIR/check_job_script.sh"

CMD="${SSH_ORIGINAL_COMMAND:-}"

die_config() { echo "agent_gate: configuration error: $1" >&2; exit 2; }

[[ -r "$CONF" ]] || die_config "missing $CONF (run hpc/install.sh)"
# shellcheck source=/dev/null
source "$CONF"
: "${STAGE_DIR:?}" "${STATE_DIR:?}" "${QSUB:?}" "${QSTAT:?}" "${QDEL:?}" "${QSELECT:?}" "${RRSYNC:?}"
: "${MAX_ACTIVE_JOBS:?}" "${MAX_CAT_BYTES:?}" "${MAX_TAIL_LINES:?}" "${JOB_NAME_PREFIX:?}"
declare -p RRSYNC_OPTS >/dev/null 2>&1 || RRSYNC_OPTS=(-no-del -munge)
declare -p READ_ROOTS >/dev/null 2>&1 || READ_ROOTS=()
declare -p PROJECTS >/dev/null 2>&1 || PROJECTS=()
: "${MAX_ACTIVE_JOBS_PER_PROJECT:=5}"
: "${SANDBOX_PYTHON:=/usr/bin/python3}" "${SANDBOX_MIN_ABI:=4}"
: "${ENABLE_RUN:=1}" "${RUN_TIMEOUT_SECONDS:=120}" "${RUN_CPU_SECONDS:=60}" "${RUN_MEM_GB:=4}"
: "${RUN_MAX_OUTPUT_BYTES:=1048576}" "${RUN_LOGIN_SHELL:=1}"
declare -p SANDBOX_NET_PORTS >/dev/null 2>&1 || SANDBOX_NET_PORTS=()
declare -p SANDBOX_JOB_WRITE_EXTRA >/dev/null 2>&1 || SANDBOX_JOB_WRITE_EXTRA=()
declare -p SANDBOX_READ_ROOTS >/dev/null 2>&1 || SANDBOX_READ_ROOTS=()
declare -p RUN_OUTPUT_FILTER >/dev/null 2>&1 || RUN_OUTPUT_FILTER=()
[[ "$ENABLE_RUN" == [01] && "$RUN_LOGIN_SHELL" == [01] ]] \
    || die_config "ENABLE_RUN and RUN_LOGIN_SHELL must be 0 or 1"
(( ${#SANDBOX_READ_ROOTS[@]} )) \
    || die_config "SANDBOX_READ_ROOTS is empty: list the system and tool folders jobs and run may read (see agent_gate.conf.example)"
for v in SANDBOX_MIN_ABI RUN_TIMEOUT_SECONDS RUN_CPU_SECONDS RUN_MEM_GB RUN_MAX_OUTPUT_BYTES; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || die_config "$v must be a whole number"
    printf -v "$v" '%d' "$((10#${!v}))"
done
for v in ${SANDBOX_NET_PORTS[@]+"${SANDBOX_NET_PORTS[@]}"}; do
    [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v > 0 && 10#$v < 65536 )) || die_config "SANDBOX_NET_PORTS: bad port '$v'"
done
for v in ${RUN_OUTPUT_FILTER[@]+"${RUN_OUTPUT_FILTER[@]}"}; do
    [[ -n "$v" ]] || die_config "RUN_OUTPUT_FILTER: empty pattern (it would drop every line)"
    rc=0; grep -E -e "$v" </dev/null >/dev/null 2>&1 || rc=$?
    (( rc <= 1 )) || die_config "RUN_OUTPUT_FILTER: bad extended regex '$v'"
done
[[ "$MAX_ACTIVE_JOBS" =~ ^[0-9]+$ && "$MAX_ACTIVE_JOBS_PER_PROJECT" =~ ^[0-9]+$ ]] \
    || die_config "MAX_ACTIVE_JOBS and MAX_ACTIVE_JOBS_PER_PROJECT must be whole numbers"
MAX_ACTIVE_JOBS=$((10#$MAX_ACTIVE_JOBS))
MAX_ACTIVE_JOBS_PER_PROJECT=$((10#$MAX_ACTIVE_JOBS_PER_PROJECT))
PROJECT_NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]{0,39}$'
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    [[ "$p" =~ $PROJECT_NAME_RE ]] \
        || die_config "project name '$p' in PROJECTS must be 1-40 chars of [A-Za-z0-9_.-], starting with a letter or digit"
done

STAGE_DIR="$(readlink -m -- "$STAGE_DIR")" || die_config "cannot resolve STAGE_DIR"
STATE_DIR="$(readlink -m -- "$STATE_DIR")" || die_config "cannot resolve STATE_DIR"
HOME_REAL="$(readlink -m -- "$HOME")"
CONF_REAL="$(readlink -m -- "$CONF")"
SSH_REAL="$(readlink -m -- "$HOME/.ssh")"

is_under() { [[ "$1" == "$2" || "$1" == "${2%/}"/* ]]; }   # ${2%/}: so that "/" works

# STAGE_DIR is agent-writable, so it must be a dedicated subdirectory: not /,
# not $HOME or any directory above it, and not a storage root or your own
# top-level directory on one (e.g. /scratch/$USER), which would expose all your data.
USER_NAME="${USER:-$(id -un)}"
[[ -n "$STAGE_DIR" ]] && ! is_under "$HOME_REAL" "$STAGE_DIR" \
    || die_config "STAGE_DIR must be a dedicated subdirectory (not /, \$HOME or a directory above \$HOME)"
for root in /home /scratch "/scratch/$USER_NAME"; do
    [[ "$STAGE_DIR" != "$(readlink -m -- "$root")" ]] \
        || die_config "STAGE_DIR must be a dedicated subdirectory, not $root itself (e.g. $root/agent_work)"
done
! is_under "$STATE_DIR" "$STAGE_DIR"   || die_config "STATE_DIR must not be inside STAGE_DIR"
! is_under "$CONF_REAL" "$STAGE_DIR"   || die_config "agent_gate.conf must not be inside STAGE_DIR"
! is_under "$SELF_DIR" "$STAGE_DIR"    || die_config "gate binaries must not be inside STAGE_DIR"
! is_under "$SSH_REAL" "$STAGE_DIR"    || die_config "~/.ssh must not be inside STAGE_DIR"

PROJECTS_DIR="$STAGE_DIR/projects"
mkdir -p "$STATE_DIR/submitted" "$PROJECTS_DIR" || die_config "cannot create directories"
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    mkdir -p "$PROJECTS_DIR/$p/jobs" "$PROJECTS_DIR/$p/logs" "$PROJECTS_DIR/$p/workdir" \
        || die_config "cannot create directories for project $p"
done

AUDIT_LOG="$STATE_DIR/gate.log"
LEDGER="$STATE_DIR/ledger.tsv"      # submitted_at  job_id  sha256  script
touch "$LEDGER"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
audit() {   # audit DECISION [detail]
    local client="${SSH_CLIENT:-}"
    client="${client%% *}"
    local detail="${2:-}"
    detail="${detail//$'\r'/ }"
    detail="${detail//$'\n'/ }"
    detail="${detail//$'\t'/ }"
    printf '%s\t%s\t%s\t%q\t%s\n' "$(date -Is)" "${client:-local}" "$1" "$CMD" "$detail" >> "$AUDIT_LOG"
}

deny() {
    audit DENY "$1"
    echo "agent_gate: DENIED: $1" >&2
    echo "agent_gate: run 'help' to list allowed commands" >&2
    exit 126
}

allow_exec() {   # log, then replace this process with the given command
    audit ALLOW
    exec "$@"
}

# Resolve a path (relative paths are relative to STAGE_DIR) and require that it
# exists and sits inside one of the given roots. Prints the resolved path.
resolve_within() {   # resolve_within PATH ROOT...
    local p="$1"; shift
    local real root rroot
    [[ "$p" == /* ]] || p="$STAGE_DIR/$p"
    real="$(readlink -e -- "$p")" || return 1
    for root in "$@"; do
        rroot="$(readlink -e -- "$root")" || continue
        if [[ "$real" == "$rroot" || "$real" == "$rroot"/* ]]; then
            printf '%s\n' "$real"; return 0
        fi
    done
    return 1
}

# Job IDs are compared on their leading part ("1234" / "1234[]"), because PBS may
# print "1234.server" in one place and "1234.server.domain" in another.
short_id() { printf '%s\n' "${1%%.*}"; }

ledger_has() {   # ledger_has JOBID
    cut -f2 "$LEDGER" | sed 's/\..*//' | grep -qxF -- "$(short_id "$1")"
}

live_job_numbers() {   # numeric IDs of your jobs the scheduler still knows (queued/running/held)
    local live
    live="$("$QSELECT" -u "${USER:-$(id -un)}" 2>/dev/null 9>&-)" || return 1
    printf '%s\n' "$live" | sed 's/\..*//' | grep -v '^[[:space:]]*$' || true
}

count_active() {   # count_active LIVE_NUMBERS [PROJECT]: gate-submitted jobs among LIVE_NUMBERS
    local live="$1" project="${2:-}"
    [[ -n "$live" ]] || { echo 0; return; }
    awk -F'\t' -v pre="${project:+$PROJECTS_DIR/$project/}" 'pre == "" || index($4, pre) == 1 { print $2 }' "$LEDGER" \
        | sed 's/\..*//' | grep -v '^[[:space:]]*$' | sort -u \
        | grep -cxF -f <(printf '%s\n' "$live") || true
}

project_of() {   # project_of REALPATH: the project a job script belongs to (projects/<project>/jobs/...)
    local rel="${1#"$PROJECTS_DIR"/}" p
    [[ "$rel" != "$1" ]] || return 1
    p="${rel%%/*}"
    [[ -n "$p" && "$rel" == "$p/jobs/"* ]] || return 1
    printf '%s\n' "$p"
}

resolve_job_script() {   # resolve_job_script ARG: sets $script and $project, or denies
    script="$(resolve_within "$1" "$PROJECTS_DIR")" \
        || deny "script must be an existing file under projects/<project>/jobs/"
    project="$(project_of "$script")" || deny "script must be under projects/<project>/jobs/"
    in_list "$project" ${PROJECTS[@]+"${PROJECTS[@]}"} \
        || deny "project '$project' is not listed in PROJECTS in agent_gate.conf; ask the human to add it"
}

is_job_id() { [[ "$1" =~ ^[0-9]+(\[[0-9]*\])?(\.[A-Za-z0-9.-]+)?$ ]]; }

check_rsync_server_args() {
    # Defense-in-depth before exec'ing rrsync: block destructive or symlink-escaping
    # flags even if older Perl rrsync is used with RRSYNC_OPTS=().
    local a short sender=0 keeps_links=0
    for a in "$@"; do
        # In `rsync --server [flags] . <paths>`, `.` or `--` ends the option list.
        [[ "$a" == "." || "$a" == "--" ]] && break
        case "$a" in
            --delete|--delete-*|--del|--remove-source-files)
                deny "rsync delete/remove options are not allowed ($a)" ;;
            --copy-links|--copy-unsafe-links|--keep-dirlinks)
                deny "rsync symlink-following options are not allowed ($a)" ;;
            --sender)
                sender=1 ;;
            --links)
                keeps_links=1 ;;
            --*)
                continue ;;
            -*)
                # Strip protocol capability suffix `e.<caps>` before inspecting short flags.
                short="${a%%e.*}"
                if [[ "$short" == *L* || "$short" == *K* ]]; then
                    deny "rsync symlink-following short flags (-L/-K) are not allowed ($a)"
                fi
                [[ "$short" == *l* ]] && keeps_links=1 ;;
        esac
    done
    # Without rrsync -munge (e.g. old Perl rrsync with RRSYNC_OPTS=()), an uploaded
    # symlink such as projects/<project>/logs/agent_x.o1234 -> ~/.bashrc would make PBS write job
    # output through it. Refuse symlink-preserving uploads in that case.
    if (( ! sender && keeps_links )) && ! in_list -munge ${RRSYNC_OPTS[@]+"${RRSYNC_OPTS[@]}"}; then
        deny "symlink-preserving uploads need rrsync -munge, which is not enabled here; upload with 'rsync -rt' instead of 'rsync -a'"
    fi
}

in_list() { local n="$1"; shift; local x; for x in "$@"; do [[ "$x" == "$n" ]] && return 0; done; return 1; }

SANDBOX_EXEC="$SELF_DIR/sandbox_exec"

# sandbox_cmd MODE PROJECT [STORED_SCRIPT]: fills SB with the command prefix that
# runs something under sandbox_exec for this project. MODE is "job" (TMPDIR/
# PBS_JOBFS, the configured TCP ports, and its own stored script readable) or
# "run" (login node: workdir only, no TCP, CPU/memory caps).
sandbox_cmd() {
    local mode="$1" project="$2" stored="${3:-}" wd d
    wd="$PROJECTS_DIR/$project/workdir"
    [[ -f "$SANDBOX_EXEC" ]] || die_config "$SANDBOX_EXEC is missing (re-run hpc/install.sh)"
    [[ -d "$wd" && ! -L "$wd" && "$(readlink -e -- "$wd")" == "$wd" ]] \
        || die_config "workdir for $project must be a real directory, not a symlink: $wd"
    SB=("$SANDBOX_PYTHON" -I "$SANDBOX_EXEC" --min-abi "$SANDBOX_MIN_ABI" --write "$wd")
    if [[ "$mode" == job ]]; then
        SB+=(--write-env TMPDIR --write-env PBS_JOBFS)
        for d in ${SANDBOX_JOB_WRITE_EXTRA[@]+"${SANDBOX_JOB_WRITE_EXTRA[@]}"}; do SB+=(--write "$d"); done
        for d in ${SANDBOX_NET_PORTS[@]+"${SANDBOX_NET_PORTS[@]}"}; do SB+=(--connect-port "$d"); done
    else
        SB+=(--cpu-seconds "$RUN_CPU_SECONDS" --mem-bytes "$(( RUN_MEM_GB * 1024 * 1024 * 1024 ))")
    fi
    # .tmp is TMPDIR for run, and for a job whose own TMPDIR is unset or not writable;
    # sandbox_exec also points Java's temporary folder at TMPDIR.
    SB+=(--cache-dir "$wd/.cache" --tmp-dir "$wd/.tmp")
    # Readable: the configured system/tool folders, what ls/cat may already show
    # (STAGE_DIR and READ_ROOTS), and a job's own stored script. Nothing else.
    # sandbox_exec skips paths missing on the node it runs on.
    for d in "${SANDBOX_READ_ROOTS[@]}" "$STAGE_DIR" ${READ_ROOTS[@]+"${READ_ROOTS[@]}"} ${stored:+"$stored"}; do
        SB+=(--read "$d")
    done
}

# Store a job script where nothing the agent or a job runs can change it, and
# write the wrapper that PBS actually runs: the same #PBS lines, then exec the
# stored script under sandbox_exec. Prints the wrapper's path.
make_sandboxed_job() {   # make_sandboxed_job SNAPSHOT SHA PROJECT ORIGINAL_PATH
    local snap="$1" sha="$2" project="$3" orig="$4" stored wrapper runner q
    mkdir -p "$STATE_DIR/scripts" || return 1
    stored="$STATE_DIR/scripts/$sha.sh"
    if [[ ! -f "$stored" ]]; then
        cp -- "$snap" "$stored.tmp.$$" && chmod 500 "$stored.tmp.$$" && mv -f -- "$stored.tmp.$$" "$stored" || return 1
    fi
    sandbox_cmd job "$project" "$stored"
    # The kernel honours the script's own #! line (e.g. #!/bin/bash -l); without one, bash runs it.
    if [[ "$(head -c 2 -- "$snap")" == '#!' ]]; then runner=("$stored"); else runner=(/bin/bash "$stored"); fi
    wrapper="$(mktemp "$STATE_DIR/submitted/pending.XXXXXX.wrapper.sh")" || return 1
    {
        printf '#!/bin/bash\n'
        grep -E '^[[:space:]]*#PBS([[:space:]]|$)' -- "$snap"
        printf '# hportalc: generated by agent_gate.sh for %s (sha256 %s).\n' "${orig#"$STAGE_DIR"/}" "$sha"
        printf '# Runs that script under sandbox_exec: writes only inside projects/%s/workdir/.\n' "$project"
        printf 'exec'
        for q in "${SB[@]}" -- "${runner[@]}"; do printf ' %q' "$q"; done
        printf '\n'
    } > "$wrapper" || return 1
    printf '%s\n' "$wrapper"
}

# ---------------------------------------------------------------------------
# Parse the request
# ---------------------------------------------------------------------------
[[ -n "$CMD" ]] || deny "interactive shells are not available; pass a command (try 'help')"
[[ "$CMD" != *$'\n'* && "$CMD" != *$'\r'* ]] || deny "multi-line commands are not allowed"

ARGV=()
read -r -a ARGV <<< "$CMD"
(( ${#ARGV[@]} > 0 )) || deny "interactive shells are not available; pass a command (try 'help')"
VERB="${ARGV[0]}"
ARGS=("${ARGV[@]:1}")

# rsync's server-side command line is generated by the rsync client and parsed by
# rrsync, so it is handed over before the metacharacter check below.
if [[ "$VERB" == rsync ]]; then
    [[ "${ARGS[0]:-}" == --server ]] || deny "only rsync transfers are allowed (rsync ... hportalc:projects/<project>/jobs/)"
    check_rsync_server_args ${ARGS[@]+"${ARGS[@]}"}
    allow_exec "$RRSYNC" ${RRSYNC_OPTS[@]+"${RRSYNC_OPTS[@]}"} "$STAGE_DIR"
fi

# `run PROJECT COMMAND...`: the one verb whose argument IS shell. It never
# reaches a shell outside the sandbox: bash -c runs inside sandbox_exec, which
# allows writes only in the project's workdir and no TCP, under CPU, memory,
# wall-clock and output caps.
if [[ "$VERB" == run ]]; then
    (( ENABLE_RUN )) || deny "run is disabled (ENABLE_RUN=0 in agent_gate.conf)"
    project="${ARGS[0]:-}"
    [[ "$project" =~ $PROJECT_NAME_RE ]] || deny "usage: run PROJECT COMMAND..."
    in_list "$project" ${PROJECTS[@]+"${PROJECTS[@]}"} \
        || deny "project '$project' is not listed in PROJECTS in agent_gate.conf; ask the human to add it"
    rest="${CMD#"${CMD%%[![:space:]]*}"}"          # drop leading spaces
    rest="${rest#run}"; rest="${rest#"${rest%%[![:space:]]*}"}"
    rest="${rest#"$project"}"; rest="${rest#"${rest%%[![:space:]]*}"}"
    [[ -n "$rest" ]] || deny "usage: run PROJECT COMMAND..."
    wd="$PROJECTS_DIR/$project/workdir"
    exec 8>"$STATE_DIR/run.$project.lock"
    if command -v flock >/dev/null 2>&1; then
        flock -n 8 || deny "another run command for project $project is still going; wait for it"
    fi
    sandbox_cmd run "$project"
    shell=(/bin/bash -c)
    (( RUN_LOGIN_SHELL )) && shell=(/bin/bash -l -c)
    audit ALLOW "run in $project"
    cd "$wd" || die_config "cannot cd to $wd"
    # A per-process memory cap (RLIMIT_AS) counts reserved address space, which
    # multithreaded libraries grow per core: keep them to one thread unless set.
    export OMP_NUM_THREADS="${OMP_NUM_THREADS:-1}" OPENBLAS_NUM_THREADS="${OPENBLAS_NUM_THREADS:-1}" \
           MKL_NUM_THREADS="${MKL_NUM_THREADS:-1}"
    # Lines matching RUN_OUTPUT_FILTER (site login-profile noise) are dropped.
    filter=(cat)
    if (( ${#RUN_OUTPUT_FILTER[@]} )); then
        filter=(grep -a -v -E)
        for v in "${RUN_OUTPUT_FILTER[@]}"; do filter+=(-e "$v"); done
    fi
    set +o pipefail
    timeout -k 5 "$RUN_TIMEOUT_SECONDS" nice -n 19 "${SB[@]}" -- "${shell[@]}" "$rest" 8>&- 2>&1 </dev/null \
        | "${filter[@]}" | head -c "$RUN_MAX_OUTPUT_BYTES"
    rc="${PIPESTATUS[0]}"
    case "$rc" in
        124)     echo "agent_gate: run stopped after ${RUN_TIMEOUT_SECONDS}s (RUN_TIMEOUT_SECONDS)" >&2 ;;
        137)     echo "agent_gate: run was killed: the ${RUN_TIMEOUT_SECONDS}s timeout, or a resource limit" >&2 ;;
        152|158) echo "agent_gate: run hit the CPU limit (RUN_CPU_SECONDS=${RUN_CPU_SECONDS} per process)" >&2 ;;
    esac
    exit "$rc"
fi

# Nothing below is ever interpreted by a shell, but rejecting shell syntax gives the
# agent a clear error instead of a confusing one (e.g. "qstat | grep" would
# otherwise pass "|" and "grep" to qstat as arguments).
if [[ "$CMD" =~ [\;\&\|\<\>\$\`\\\(\)\{\}\*\?\!\~\"\'] ]]; then
    deny "shell syntax (pipes, redirects, globs, quotes, variables) is not supported; send one plain command"
fi

cd "$STAGE_DIR" || die_config "cannot cd to $STAGE_DIR"

case "$VERB" in

help)
    audit ALLOW
    roots_display=("$STAGE_DIR")
    for r in ${READ_ROOTS[@]+"${READ_ROOTS[@]}"}; do
        rr="$(readlink -m -- "$r" 2>/dev/null || printf '%s' "$r")"
        seen=0
        for ex in "${roots_display[@]}"; do [[ "$ex" == "$rr" ]] && seen=1; done
        (( seen )) || roots_display+=("$rr")
    done
    cat <<EOF
agent_gate: allowed commands (each runs alone; no pipes, globs or quotes, except inside run)

  rsync ... hportalc:PATH             upload/download files inside $STAGE_DIR (via rrsync; --delete and -L/-K are refused)
  check  projects/P/jobs/NAME.sh      validate a job script without submitting it
  qsub   [-W depend=TYPE:ID[:ID]] projects/P/jobs/NAME.sh
                                      validate, then submit; scheduler output defaults to projects/P/logs/
  jobs   [P]                          list jobs submitted through this gate (optionally for one project)
  qstat  [ARGS]                       read-only scheduler queries (e.g. qstat -f ID, qstat -u ${USER:-you})
  qdel   ID [ID...]                   cancel jobs that were submitted through this gate
  ls     [-l|-a|-h|-t|-1 ...] [PATH]  list a directory under the read roots
  head|tail [-n N] PATH               show part of a file (N <= $MAX_TAIL_LINES, capped at $MAX_CAT_BYTES bytes)
  cat    PATH                         show a small file (<= $MAX_CAT_BYTES bytes)
$( (( ENABLE_RUN )) && printf '  run    P COMMAND...                 run a short shell command in projects/P/workdir (pipes and quotes allowed;\n                                      sandboxed, no network, <= %ss, %s CPU-s, %sG, %s bytes of output)\n' "$RUN_TIMEOUT_SECONDS" "$RUN_CPU_SECONDS" "$RUN_MEM_GB" "$RUN_MAX_OUTPUT_BYTES")

Relative paths are relative to $STAGE_DIR.
Projects (P): ${PROJECTS[*]:-(none configured)}
Read roots: ${roots_display[*]}
Sandbox: jobs and run write only in projects/P/workdir (jobs also \$TMPDIR); jobs reach TCP ports ${SANDBOX_NET_PORTS[*]:-none} only, run none
         TMPDIR is projects/P/workdir/.tmp for run (and for jobs without a writable \$TMPDIR); Java follows TMPDIR
Limits: name ${JOB_NAME_PREFIX}*, <= ${MAX_NCPUS:-?} cpus, <= ${MAX_MEM_GB:-?}G mem, <= ${MAX_WALLTIME_HOURS:-?}h walltime,
        <= $MAX_ACTIVE_JOBS_PER_PROJECT active jobs per project$( (( MAX_ACTIVE_JOBS > 0 )) && printf ', <= %s in total' "$MAX_ACTIVE_JOBS")
EOF
    exit 0 ;;

check)
    [[ ${#ARGS[@]} -eq 1 ]] || deny "usage: check projects/<project>/jobs/NAME.sh"
    resolve_job_script "${ARGS[0]}"
    audit ALLOW
    exec "$CHECKER" --config "$CONF" "$script" ;;

qsub)
    dep=()
    if [[ "${ARGS[0]:-}" == -W ]]; then
        [[ "${ARGS[1]:-}" =~ ^depend=(afterok|afterany|afternotok):[0-9]+(\[[0-9]*\])?(\.[A-Za-z0-9.-]+)?(:[0-9]+(\[[0-9]*\])?(\.[A-Za-z0-9.-]+)?)*$ ]] \
            || deny "only '-W depend=afterok|afterany|afternotok:JOBID[:JOBID...]' is accepted on the command line"
        dep=(-W "${ARGS[1]}")
        ARGS=("${ARGS[@]:2}")
    fi
    [[ ${#ARGS[@]} -eq 1 && "${ARGS[0]}" != -* ]] \
        || deny "usage: qsub [-W depend=afterok:JOBID] projects/<project>/jobs/NAME.sh (put all other options in #PBS lines; interactive jobs are not available)"
    resolve_job_script "${ARGS[0]}"
    [[ -f "$script" && "$script" == *.sh ]] || deny "script must be a regular .sh file"

    # Serialize active-job checks, qsub, and ledger updates when flock is available.
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$STATE_DIR/qsub.lock"
        flock -w 30 9 || deny "timed out waiting for qsub lock; retry shortly"
    fi

    # Snapshot to a private temp file outside STAGE_DIR BEFORE checking and
    # submitting, eliminating TOCTOU races with concurrent rsync uploads.
    snap="$(mktemp "$STATE_DIR/submitted/pending.XXXXXX.sh")" || die_config "cannot create snapshot file"
    cleanup_snap() { [[ -n "${snap:-}" && -f "$snap" ]] && rm -f -- "$snap"; }
    trap cleanup_snap EXIT
    cp -- "$script" "$snap" || die_config "cannot snapshot job script"

    if ! report="$("$CHECKER" --config "$CONF" "$snap")"; then
        printf '%s\n' "$report" >&2
        deny "job script failed policy checks"
    fi

    live="$(live_job_numbers)" || deny "could not query the scheduler (qselect) to count active jobs"
    active="$(count_active "$live" "$project")"
    (( active < MAX_ACTIVE_JOBS_PER_PROJECT )) \
        || deny "$active agent jobs already queued/running for project $project (limit $MAX_ACTIVE_JOBS_PER_PROJECT); wait or qdel one"
    if (( MAX_ACTIVE_JOBS > 0 )); then
        total="$(count_active "$live")"
        (( total < MAX_ACTIVE_JOBS )) \
            || deny "$total agent jobs already queued/running across all projects (overall limit $MAX_ACTIVE_JOBS); wait for some to finish"
    fi

    sha="$(sha256sum -- "$snap" | cut -d' ' -f1)"

    wrapper=""
    cleanup_snap() { [[ -n "${snap:-}" && -f "$snap" ]] && rm -f -- "$snap"; [[ -n "${wrapper:-}" && -f "$wrapper" ]] && rm -f -- "$wrapper"; }
    wrapper="$(make_sandboxed_job "$snap" "$sha" "$project" "$script")" || die_config "cannot write the sandbox wrapper"

    # PBS writes stdout/stderr to the submission directory unless -o/-e say otherwise.
    cd "$PROJECTS_DIR/$project/logs" || die_config "cannot cd to projects/$project/logs"
    # 9>&- : don't let qsub (or any helper process it leaves behind, e.g. PBS Pro's
    # qsub daemon) inherit the lock, or later submissions would wait on it.
    if ! out="$("$QSUB" ${dep[@]+"${dep[@]}"} "$wrapper" 2>&1 9>&-)"; then
        audit FAIL "qsub: $out"
        echo "agent_gate: qsub failed: $out" >&2
        exit 1
    fi
    jobid="$(printf '%s\n' "$out" | tail -n1 | tr -d '[:space:]')"
    if ! is_job_id "$jobid"; then
        # The job may well have been submitted, so keep the exact script for the audit trail.
        kept="$STATE_DIR/submitted/unparsed_$(date +%Y%m%dT%H%M%S)_${sha:0:12}.sh"
        mv -- "$snap" "$kept" 2>/dev/null && snap=""
        [[ -n "$wrapper" ]] && mv -- "$wrapper" "${kept%.sh}.wrapper.sh" 2>/dev/null && wrapper=""
        audit FAIL "unrecognised qsub output (script kept as $kept): $out"
        echo "agent_gate: submitted, but could not parse a job ID from: $out" >&2
        exit 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$(date -Is)" "$jobid" "$sha" "$script" >> "$LEDGER"
    if mv -- "$snap" "$STATE_DIR/submitted/${jobid}.sh" 2>/dev/null; then
        snap=""
    fi
    if mv -- "$wrapper" "$STATE_DIR/submitted/${jobid}.wrapper.sh" 2>/dev/null; then
        wrapper=""
    fi
    audit ALLOW "submitted $jobid for project $project ($report)"
    echo "$jobid"
    exit 0 ;;

jobs)
    [[ ${#ARGS[@]} -le 1 ]] || deny "usage: jobs [PROJECT]"
    want="${ARGS[0]:-}"
    [[ -z "$want" || "$want" =~ $PROJECT_NAME_RE ]] || deny "'$want' is not a project name"
    audit ALLOW
    printf 'submitted_at\tjob_id\tproject\tscript\n'
    while IFS=$'\t' read -r at id _sha path; do
        p="$(project_of "$path")" || p="-"
        [[ -z "$want" || "$p" == "$want" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$at" "$id" "$p" "${path#"$STAGE_DIR"/}"
    done < "$LEDGER"
    exit 0 ;;

qstat)
    qstat_arg_re='^[][A-Za-z0-9._:=,+-]+$'   # disallow '@' (remote PBS servers)
    needs_scope=0
    has_scope=0
    expect_val=""
    for a in ${ARGS[@]+"${ARGS[@]}"}; do
        [[ "$a" =~ $qstat_arg_re ]] || deny "unsupported qstat argument '$a'"
        if [[ -n "$expect_val" ]]; then
            [[ "$expect_val" == "u" ]] && has_scope=1
            expect_val=""
            continue
        fi
        if [[ "$a" == -* ]]; then
            case "$a" in
                -u) expect_val="u" ;;
                -u*) has_scope=1 ;;
                -F) expect_val="F" ;;
                -F*) ;;
                -*)
                    flags_part="${a#-}"
                    [[ -n "$flags_part" && "$flags_part" =~ ^[fxwasnt1QqBGMTrHEi]+$ ]] \
                        || deny "unsupported qstat flag '$a'"
                    [[ "$flags_part" == *f* || "$flags_part" == *x* ]] && needs_scope=1 ;;
            esac
        else
            has_scope=1
        fi
    done
    [[ -z "$expect_val" ]] || deny "qstat -$expect_val requires a value"
    if (( needs_scope && ! has_scope )); then
        deny "qstat -f/-x requires a job ID or -u USER (avoid dumping all cluster jobs)"
    fi
    allow_exec "$QSTAT" ${ARGS[@]+"${ARGS[@]}"} ;;

qdel)
    [[ ${#ARGS[@]} -ge 1 ]] || deny "usage: qdel JOBID [JOBID...]"
    for id in "${ARGS[@]}"; do
        is_job_id "$id" || deny "'$id' is not a job ID"
        ledger_has "$id" || deny "job $id was not submitted through the gate; refusing to delete it"
    done
    allow_exec "$QDEL" "${ARGS[@]}" ;;

ls)
    flags=(); paths=()
    for a in ${ARGS[@]+"${ARGS[@]}"}; do
        if [[ "$a" == -* ]]; then
            [[ "$a" =~ ^-[lahtrS1]+$ ]] || deny "ls flag '$a' not allowed (use combinations of -l -a -h -t -r -S -1)"
            flags+=("$a")
        else
            paths+=("$a")
        fi
    done
    [[ ${#paths[@]} -le 1 ]] || deny "ls takes at most one path"
    target="$(resolve_within "${paths[0]:-.}" "$STAGE_DIR" ${READ_ROOTS[@]+"${READ_ROOTS[@]}"})" || deny "path is outside the read roots or does not exist"
    allow_exec ls ${flags[@]+"${flags[@]}"} -- "$target" ;;

head|tail)
    n=10; rest=()
    while [[ ${#ARGS[@]} -gt 0 ]]; do
        case "${ARGS[0]}" in
            -n) n="${ARGS[1]:-}"; ARGS=("${ARGS[@]:2}") ;;
            -n*) n="${ARGS[0]#-n}"; ARGS=("${ARGS[@]:1}") ;;
            -*) deny "only -n N is supported for $VERB" ;;
            *) rest+=("${ARGS[0]}"); ARGS=("${ARGS[@]:1}") ;;
        esac
    done
    [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n <= MAX_TAIL_LINES )) || deny "-n must be a number <= $MAX_TAIL_LINES"
    [[ ${#rest[@]} -eq 1 ]] || deny "usage: $VERB [-n N] PATH"
    target="$(resolve_within "${rest[0]}" "$STAGE_DIR" ${READ_ROOTS[@]+"${READ_ROOTS[@]}"})" || deny "path is outside the read roots or does not exist"
    [[ -f "$target" ]] || deny "not a regular file"
    audit ALLOW
    set +o pipefail
    "$VERB" -n "$((10#$n))" -- "$target" | head -c "$MAX_CAT_BYTES"
    exit "${PIPESTATUS[1]}" ;;

cat)
    [[ ${#ARGS[@]} -eq 1 ]] || deny "usage: cat PATH"
    target="$(resolve_within "${ARGS[0]}" "$STAGE_DIR" ${READ_ROOTS[@]+"${READ_ROOTS[@]}"})" || deny "path is outside the read roots or does not exist"
    [[ -f "$target" ]] || deny "not a regular file"
    size="$(stat -c %s -- "$target")"
    (( size <= MAX_CAT_BYTES )) || deny "file is $size bytes (limit $MAX_CAT_BYTES); use head or tail"
    allow_exec cat -- "$target" ;;

*)
    deny "'$VERB' is not an allowed command" ;;
esac
