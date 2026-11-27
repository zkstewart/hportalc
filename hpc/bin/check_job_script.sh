#!/bin/bash
# check_job_script.sh -- validate a PBS job script against the agent job policy.
#
# Usage: check_job_script.sh --config FILE SCRIPT
#
# Prints one "REJECT: ..." line per problem and exits 1, or prints a one-line
# "OK: ..." summary and exits 0. Exit 2 means a usage/configuration error.
#
# Used in two places with the same config:
#   * on the HPC, by agent_gate.sh before every qsub (the enforcing check);
#   * on the local PC, by the Claude Code hook before upload (an early warning).
#
# The policy (limits, denylist) lives in agent_gate.conf; see config/agent_gate.conf.example.

set -uo pipefail

usage() { echo "usage: $(basename "$0") --config FILE SCRIPT" >&2; exit 2; }

CONF=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) [[ $# -ge 2 ]] || usage; CONF="$2"; shift 2 ;;
        -h|--help) usage ;;
        -*) usage ;;
        *) break ;;
    esac
done
[[ $# -eq 1 && -n "$CONF" ]] || usage
SCRIPT="$1"

[[ -r "$CONF" ]] || { echo "check_job_script: cannot read config $CONF" >&2; exit 2; }
# shellcheck source=/dev/null
source "$CONF"

: "${JOB_NAME_PREFIX:?config must set JOB_NAME_PREFIX}"
: "${MAX_WALLTIME_HOURS:?}" "${MAX_NCPUS:?}" "${MAX_MEM_GB:?}" "${MAX_ARRAY_SUBJOBS:?}"
: "${STAGE_DIR:?config must set STAGE_DIR}"
declare -p DENY_PATTERNS >/dev/null 2>&1 || DENY_PATTERNS=()
declare -p ALLOWED_W_DIRECTIVES >/dev/null 2>&1 || ALLOWED_W_DIRECTIVES=(depend)

[[ -f "$SCRIPT" && -r "$SCRIPT" ]] || { echo "REJECT: $SCRIPT is not a readable regular file"; exit 1; }

problems=()
reject() { problems+=("$1"); }

# ---------------------------------------------------------------------------
# Unit helpers
# ---------------------------------------------------------------------------

# walltime -> seconds. Accepts SS, MM:SS, HH:MM:SS (fields may exceed 59).
walltime_to_s() {
    local w="$1" h=0 m=0 s=0
    IFS=: read -r -a f <<< "$w"
    case ${#f[@]} in
        1) s=${f[0]} ;;
        2) m=${f[0]}; s=${f[1]} ;;
        3) h=${f[0]}; m=${f[1]}; s=${f[2]} ;;
        *) return 1 ;;
    esac
    [[ "$h$m$s" =~ ^[0-9]+$ ]] || return 1
    echo $(( 10#$h * 3600 + 10#$m * 60 + 10#$s ))
}

# memory -> KiB. Accepts N, Nb, Nkb, Nmb, Ngb, Ntb (and k/m/g/t), any case.
mem_to_kb() {
    local v="${1,,}"
    [[ "$v" =~ ^([0-9]+)(b|k|kb|m|mb|g|gb|t|tb)?$ ]] || return 1
    local n=$((10#${BASH_REMATCH[1]})) u="${BASH_REMATCH[2]}"
    case "$u" in
        ""|b) echo $(( (n + 1023) / 1024 )) ;;
        k|kb) echo "$n" ;;
        m|mb) echo $(( n * 1024 )) ;;
        g|gb) echo $(( n * 1024 * 1024 )) ;;
        t|tb) echo $(( n * 1024 * 1024 * 1024 )) ;;
    esac
}

# ---------------------------------------------------------------------------
# Parse #PBS directives (all of them, anywhere in the file: stricter than PBS)
# ---------------------------------------------------------------------------
job_name=""
walltime_s=""
ncpus=""
mem_kb=""
array_n=1

apply_resource() {   # apply_resource KEY VALUE [MULTIPLIER]
    local k="$1" v="$2" mult="${3:-1}" x
    case "$k" in
        walltime)
            x=$(walltime_to_s "$v") || { reject "unparseable walltime '$v'"; return; }
            walltime_s=$x ;;
        ncpus)
            [[ "$v" =~ ^[0-9]+$ ]] || { reject "unparseable ncpus '$v'"; return; }
            ncpus=$(( ${ncpus:-0} + 10#$v * mult )) ;;
        mem)
            x=$(mem_to_kb "$v") || { reject "unparseable mem '$v'"; return; }
            mem_kb=$(( ${mem_kb:-0} + x * mult )) ;;
        ngpus)
            [[ "$v" == 0 ]] || reject "GPU requests are not allowed for agent jobs (ngpus=$v)" ;;
    esac
}

parse_resource_list() {   # e.g. "walltime=12:00:00,mem=8G" or "select=2:ncpus=4:mem=8gb"
    local item k v
    IFS=, read -r -a items <<< "$1"
    for item in "${items[@]}"; do
        [[ "$item" == *=* ]] || { reject "unparseable resource '$item'"; continue; }
        k="${item%%=*}"; v="${item#*=}"
        if [[ "$k" == select ]]; then
            local chunks="${v%%:*}" rest="" part
            [[ "$v" == *:* ]] && rest="${v#*:}"
            [[ "$chunks" =~ ^[0-9]+$ ]] || { reject "unparseable select '$v'"; continue; }
            IFS=: read -r -a parts <<< "$rest"
            for part in "${parts[@]}"; do
                [[ "$part" == *=* ]] || continue
                apply_resource "${part%%=*}" "${part#*=}" "$chunks"
            done
        else
            apply_resource "$k" "$v"
        fi
    done
}

check_output_path() {   # -o / -e must stay inside STAGE_DIR (or be relative, which lands in STAGE_DIR/logs)
    local opt="$1" p="$2"
    if [[ "$p" == *..* || "$p" == *:* ]]; then
        reject "#PBS $opt path '$p' must not contain '..' or 'host:'"
    elif [[ "$p" == /* && "$p" != "$STAGE_DIR"/* ]]; then
        reject "#PBS $opt path '$p' must be inside $STAGE_DIR"
    fi
}

while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*#PBS([[:space:]]|$) ]] || continue
    body="${line#*#PBS}"
    read -r -a toks <<< "$body"
    i=0
    while (( i < ${#toks[@]} )); do
        t="${toks[i]}"
        # Split "-lfoo=bar" into opt "-l" and value "foo=bar"; "-l foo=bar" takes the next token.
        if [[ "$t" =~ ^-([A-Za-z])(.*)$ ]]; then
            opt="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
            takes_value=1
            case "$opt" in
                I|V|h|z|X) takes_value=0 ;;
            esac
            if (( takes_value )) && [[ -z "$val" ]]; then
                i=$((i + 1)); val="${toks[i]:-}"
            fi
        else
            reject "unexpected token '$t' in directive: $line"
            i=$((i + 1)); continue
        fi
        case "$opt" in
            N)
                job_name="$val" ;;
            l)
                parse_resource_list "$val" ;;
            J)
                if [[ "$val" =~ ^([0-9]+)-([0-9]+)(:([0-9]+))?$ ]]; then
                    s=${BASH_REMATCH[1]} e=${BASH_REMATCH[2]} st=${BASH_REMATCH[4]:-1}
                    (( st > 0 && e >= s )) || { reject "bad array range '$val'"; }
                    (( st > 0 )) && array_n=$(( (e - s) / st + 1 ))
                else
                    reject "unparseable array range '$val'"
                fi ;;
            I|X)
                reject "interactive jobs (-$opt) cannot be submitted through the gate" ;;
            h)
                reject "held jobs (-h) are not allowed; use -W depend=afterok:JOBID to sequence jobs" ;;
            z)
                reject "-z suppresses the job ID, which the gate needs for its ledger" ;;
            W)
                wkey="${val%%=*}"
                ok=0
                for a in "${ALLOWED_W_DIRECTIVES[@]}"; do [[ "$wkey" == "$a" ]] && ok=1; done
                (( ok )) || reject "#PBS -W $wkey is not allowed (allowed: ${ALLOWED_W_DIRECTIVES[*]})" ;;
            o|e)
                check_output_path "-$opt" "$val" ;;
        esac
        i=$((i + 1))
    done
done < "$SCRIPT"

# ---------------------------------------------------------------------------
# Policy checks
# ---------------------------------------------------------------------------
if [[ -z "$job_name" ]]; then
    reject "missing '#PBS -N ${JOB_NAME_PREFIX}<name>'"
elif [[ "$job_name" != "$JOB_NAME_PREFIX"* ]]; then
    reject "job name '$job_name' must start with '$JOB_NAME_PREFIX'"
elif ! [[ "$job_name" =~ ^[A-Za-z][A-Za-z0-9_.-]{0,62}$ ]]; then
    reject "job name '$job_name' must be <=63 chars of [A-Za-z0-9_.-], starting with a letter"
fi

if [[ -z "$walltime_s" ]]; then
    reject "missing '#PBS -l walltime=HH:MM:SS' (explicit walltime is required)"
elif (( walltime_s > MAX_WALLTIME_HOURS * 3600 )); then
    reject "walltime $((walltime_s / 3600))h exceeds limit of ${MAX_WALLTIME_HOURS}h"
fi

if [[ -z "$ncpus" ]]; then
    reject "missing ncpus (e.g. '#PBS -l ncpus=4')"
elif (( ncpus > MAX_NCPUS )); then
    reject "ncpus=$ncpus exceeds limit of $MAX_NCPUS"
fi

if [[ -z "$mem_kb" ]]; then
    reject "missing mem (e.g. '#PBS -l mem=8G')"
elif (( mem_kb > MAX_MEM_GB * 1024 * 1024 )); then
    reject "mem $(( mem_kb / 1024 / 1024 ))G exceeds limit of ${MAX_MEM_GB}G"
fi

if (( array_n > 1 && array_n > MAX_ARRAY_SUBJOBS )); then
    if (( MAX_ARRAY_SUBJOBS == 0 )); then
        reject "array jobs (#PBS -J) are not allowed"
    else
        reject "array of $array_n subjobs exceeds limit of $MAX_ARRAY_SUBJOBS"
    fi
fi

# Content denylist: applied to every line that is not a full-line comment.
lineno=0
while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    for pat in "${DENY_PATTERNS[@]}"; do
        if printf '%s\n' "$line" | grep -Eq -- "$pat"; then
            reject "line $lineno matches denied pattern /$pat/: ${line#"${line%%[![:space:]]*}"}"
        fi
    done
done < "$SCRIPT"

# ---------------------------------------------------------------------------
if (( ${#problems[@]} > 0 )); then
    for p in "${problems[@]}"; do echo "REJECT: $p"; done
    exit 1
fi

printf 'OK: name=%s ncpus=%s mem=%sG walltime=%sh%s\n' \
    "$job_name" "$ncpus" \
    "$(awk -v k="$mem_kb" 'BEGIN{printf "%.1f", k/1048576}')" \
    "$(awk -v s="$walltime_s" 'BEGIN{printf "%.2f", s/3600}')" \
    "$( (( array_n > 1 )) && echo " array=$array_n" )"
exit 0
