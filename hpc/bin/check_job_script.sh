#!/bin/bash
# check_job_script.sh -- validate a PBS job script against the agent job policy.
#
# Usage: check_job_script.sh --config FILE [--content-only] SCRIPT
#
# Prints one "REJECT: ..." line per problem and exits 1, or prints a one-line
# "OK: ..." summary and exits 0. Exit 2 means a usage/configuration error.
#
# Used in two places with the same config:
#   * on the HPC, by agent_gate.sh before every qsub (the enforcing check);
#   * on the local PC, by the Claude Code hook before upload (an early warning).
#
# With --content-only, skips #PBS header/resource/nounset checks and validates
# only line endings, bash syntax, and content denylist patterns (useful for
# non-PBS helper .sh scripts uploaded alongside jobs).
#
# With SANDBOX=1 in the config, jobs run under sandbox_exec, which stops every
# write outside the project's workdir. Then job scripts are checked against the
# short DENY_PATTERNS_SANDBOXED list instead of DENY_PATTERNS, and helper
# scripts (--content-only) get only the line-ending and syntax checks.
#
# The policy (limits, denylist) lives in agent_gate.conf; see config/agent_gate.conf.example.

set -uo pipefail

usage() { echo "usage: $(basename "$0") --config FILE [--content-only] SCRIPT" >&2; exit 2; }

CONF=""
CONTENT_ONLY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --config) [[ $# -ge 2 ]] || usage; CONF="$2"; shift 2 ;;
        --content-only) CONTENT_ONLY=1; shift ;;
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
STAGE_DIR="${STAGE_DIR%/}"

declare -p DENY_PATTERNS >/dev/null 2>&1 || DENY_PATTERNS=()
declare -p DENY_PATTERNS_SANDBOXED >/dev/null 2>&1 || DENY_PATTERNS_SANDBOXED=()
SANDBOX="${SANDBOX:-0}"
[[ "$SANDBOX" == 1 ]] || SANDBOX=0
if (( SANDBOX )); then
    if (( CONTENT_ONLY )); then
        ACTIVE_PATTERNS=()                  # helpers: nothing they do can reach outside the workdir
    else
        ACTIVE_PATTERNS=(${DENY_PATTERNS_SANDBOXED[@]+"${DENY_PATTERNS_SANDBOXED[@]}"})
    fi
else
    ACTIVE_PATTERNS=(${DENY_PATTERNS[@]+"${DENY_PATTERNS[@]}"})
fi
declare -p ALLOWED_W_DIRECTIVES >/dev/null 2>&1 || ALLOWED_W_DIRECTIVES=(depend)
declare -p ALLOWED_PBS_OPTS >/dev/null 2>&1 || ALLOWED_PBS_OPTS=(N l P j o e W J)
declare -p ALLOWED_QUEUES >/dev/null 2>&1 || ALLOWED_QUEUES=()
declare -p ALLOWED_RESOURCES >/dev/null 2>&1 || ALLOWED_RESOURCES=(walltime ncpus mem select mpiprocs ompthreads jobfs ngpus)
REQUIRE_NOUNSET="${REQUIRE_NOUNSET:-1}"
CHECK_BASH_SYNTAX="${CHECK_BASH_SYNTAX:-1}"

[[ -f "$SCRIPT" && -r "$SCRIPT" ]] || { echo "REJECT: $SCRIPT is not a readable regular file"; exit 1; }

problems=()
reject() { problems+=("$1"); }
delete_hint=0

in_array() {
    local needle="$1"; shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

# ---------------------------------------------------------------------------
# Basic script hygiene: CRLF line endings & bash syntax
# ---------------------------------------------------------------------------
if LC_ALL=C grep -q $'\r' "$SCRIPT"; then
    reject "script contains Windows CRLF (\\r\\n) line endings; convert to LF (e.g. dos2unix)"
fi

if (( CHECK_BASH_SYNTAX )); then
    if ! syn_err="$(bash -n "$SCRIPT" 2>&1)"; then
        reject "bash syntax error: ${syn_err//$'\n'/ | }"
    fi
fi

# ---------------------------------------------------------------------------
# Unit helpers
# ---------------------------------------------------------------------------

# walltime -> seconds. Accepts SS, MM:SS, HH:MM:SS (fields may exceed 59).
walltime_to_s() {
    local w="$1" h=0 m=0 s=0
    local -a f=()
    IFS=: read -r -a f <<< "$w"
    case ${#f[@]} in
        1) s=${f[0]} ;;
        2) m=${f[0]}; s=${f[1]} ;;
        3) h=${f[0]}; m=${f[1]}; s=${f[2]} ;;
        *) return 1 ;;
    esac
    [[ "$h" =~ ^[0-9]+$ && "$m" =~ ^[0-9]+$ && "$s" =~ ^[0-9]+$ ]] || return 1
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
has_array=0

depend_val_re='^(afterok|afterany|afternotok):[0-9]+(\[[0-9]*\])?(\.[A-Za-z0-9.-]+)?(:[0-9]+(\[[0-9]*\])?(\.[A-Za-z0-9.-]+)?)*$'

apply_resource() {   # apply_resource KEY VALUE [MULTIPLIER]
    local k="$1" v="$2" mult="${3:-1}" x
    if ! in_array "$k" ${ALLOWED_RESOURCES[@]+"${ALLOWED_RESOURCES[@]}"}; then
        reject "PBS resource '$k' is not allowed (allowed: ${ALLOWED_RESOURCES[*]})"
        return
    fi
    case "$k" in
        walltime)
            if [[ -n "$walltime_s" ]]; then
                reject "duplicate walltime specification ('$v')"
                return
            fi
            x=$(walltime_to_s "$v") || { reject "unparseable walltime '$v'"; return; }
            (( x > 0 )) || { reject "walltime must be > 0 (got '$v')"; return; }
            walltime_s=$x ;;
        ncpus)
            [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v > 0 )) || { reject "unparseable or zero ncpus '$v'"; return; }
            ncpus=$(( ${ncpus:-0} + 10#$v * mult )) ;;
        mem)
            x=$(mem_to_kb "$v") || { reject "unparseable mem '$v'"; return; }
            (( x > 0 )) || { reject "mem must be > 0 (got '$v')"; return; }
            mem_kb=$(( ${mem_kb:-0} + x * mult )) ;;
        ngpus)
            [[ "$v" == 0 ]] || reject "GPU requests are not allowed for agent jobs (ngpus=$v)" ;;
        mpiprocs|ompthreads)
            [[ "$v" =~ ^[0-9]+$ ]] && (( 10#$v > 0 )) || { reject "unparseable $k '$v'"; return; }
            (( 10#$v * mult <= MAX_NCPUS )) || reject "$k=$(( 10#$v * mult )) exceeds ncpus limit of $MAX_NCPUS" ;;
        jobfs)
            mem_to_kb "$v" >/dev/null || { reject "unparseable jobfs '$v'"; return; } ;;
    esac
}

parse_select_spec() {   # e.g. "2:ncpus=4:mem=8gb" or "1:ncpus=4:mem=8gb+2:ncpus=2:mem=4gb" or "4"
    local spec="$1"
    local -a chunk_specs=() parts=()
    local cs chunks rest part has_ncpus pk pv
    IFS=+ read -r -a chunk_specs <<< "$spec"
    [[ ${#chunk_specs[@]} -ge 1 ]] || { reject "unparseable select '$spec'"; return; }
    for cs in "${chunk_specs[@]}"; do
        [[ -n "$cs" ]] || { reject "unparseable select '$spec'"; continue; }
        chunks="${cs%%:*}"
        rest=""
        [[ "$cs" == *:* ]] && rest="${cs#*:}"
        if ! [[ "$chunks" =~ ^[0-9]+$ ]] || (( 10#$chunks <= 0 )); then
            reject "unparseable select chunk count '$chunks' in '$spec'"
            continue
        fi
        chunks=$((10#$chunks))
        has_ncpus=0
        if [[ -n "$rest" ]]; then
            IFS=: read -r -a parts <<< "$rest"
            for part in "${parts[@]}"; do
                [[ "$part" == *=* ]] || { reject "unparseable select attribute '$part' in '$spec'"; continue; }
                pk="${part%%=*}"; pv="${part#*=}"
                [[ "$pk" == select ]] && { reject "nested select attribute in '$spec'"; continue; }
                [[ "$pk" == ncpus ]] && has_ncpus=1
                apply_resource "$pk" "$pv" "$chunks"
            done
        fi
        # PBS allocates at least 1 CPU per chunk when ncpus is omitted (e.g. select=100).
        if (( ! has_ncpus )); then
            ncpus=$(( ${ncpus:-0} + chunks ))
        fi
    done
}

parse_resource_list() {   # e.g. "walltime=12:00:00,mem=8G" or "select=2:ncpus=4:mem=8gb"
    local -a items=()
    local item k v
    [[ -n "$1" ]] || { reject "empty #PBS -l resource specification"; return; }
    IFS=, read -r -a items <<< "$1"
    for item in "${items[@]}"; do
        [[ "$item" == *=* ]] || { reject "unparseable resource '$item'"; continue; }
        k="${item%%=*}"; v="${item#*=}"
        if [[ "$k" == select ]]; then
            if ! in_array select ${ALLOWED_RESOURCES[@]+"${ALLOWED_RESOURCES[@]}"}; then
                reject "PBS resource 'select' is not allowed"
                continue
            fi
            parse_select_spec "$v"
        else
            apply_resource "$k" "$v"
        fi
    done
}

check_output_path() {   # -o / -e must stay inside STAGE_DIR (or be relative, which lands in projects/<project>/logs)
    local opt="$1" p="$2"
    if [[ -z "$p" ]]; then
        reject "#PBS $opt requires a path"
    elif [[ "$p" == *..* || "$p" == *:* || "$p" == *~* || "$p" == *\$* ]]; then
        reject "#PBS $opt path '$p' must not contain '..', 'host:', '~', or '\$'"
    elif [[ "$p" == /* && "$p" != "$STAGE_DIR"/* ]]; then
        reject "#PBS $opt path '$p' must be inside $STAGE_DIR"
    fi
}

check_w_directive() {   # validate comma-separated attr=val list in #PBS -W
    local val="$1"
    [[ -n "$val" ]] || { reject "#PBS -W requires a value"; return; }
    local -a witems=()
    local item wkey wval
    IFS=, read -r -a witems <<< "$val"
    for item in "${witems[@]}"; do
        [[ "$item" == *=* ]] || { reject "#PBS -W '$item' must be key=value"; continue; }
        wkey="${item%%=*}"
        wval="${item#*=}"
        if ! in_array "$wkey" ${ALLOWED_W_DIRECTIVES[@]+"${ALLOWED_W_DIRECTIVES[@]}"}; then
            reject "#PBS -W $wkey is not allowed (allowed: ${ALLOWED_W_DIRECTIVES[*]})"
            continue
        fi
        if [[ "$wkey" == depend ]] && ! [[ "$wval" =~ $depend_val_re ]]; then
            reject "#PBS -W depend='$wval' has unsupported syntax (use afterok|afterany|afternotok:JOBID[:JOBID...])"
        fi
    done
}

if (( ! CONTENT_ONLY )); then
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*#PBS([[:space:]]|$) ]] || continue
        body="${line#*#PBS}"
        if [[ "$body" =~ [\"\'\`\\] || "$body" == *'$('* ]]; then
            reject "quotes, backticks, backslashes, and command substitutions are not allowed in #PBS directives: $line"
            continue
        fi
        read -r -a toks <<< "$body"
        i=0
        while (( i < ${#toks[@]} )); do
            t="${toks[i]}"
            if [[ "$t" =~ ^-([A-Za-z])(.*)$ ]]; then
                opt="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
            else
                reject "unexpected token '$t' in directive: $line"
                i=$((i + 1)); continue
            fi

            # Reject disallowed options early with helpful messages (and reject bundled flags).
            case "$opt" in
                I|X)
                    reject "interactive jobs (-$opt) cannot be submitted through the gate"
                    i=$((i + 1)); continue ;;
                h)
                    reject "held jobs (-h) are not allowed; use -W depend=afterok:JOBID to sequence jobs"
                    i=$((i + 1)); continue ;;
                z)
                    reject "-z suppresses the job ID, which the gate needs for its ledger"
                    i=$((i + 1)); continue ;;
                S)
                    reject "custom job shell (-S) is not allowed"
                    # Skip its value too (e.g. '#PBS -S /usr/bin/python3'), so it isn't reported a second time.
                    if [[ -z "$val" && "${toks[i+1]:-}" != -* ]]; then i=$((i + 1)); fi
                    i=$((i + 1)); continue ;;
                q)
                    if [[ -z "$val" ]]; then i=$((i + 1)); val="${toks[i]:-}"; fi
                    if (( ${#ALLOWED_QUEUES[@]} > 0 )) && in_array "$val" "${ALLOWED_QUEUES[@]}"; then
                        i=$((i + 1)); continue
                    fi
                    reject "queue selection (-q '$val') is not allowed"
                    i=$((i + 1)); continue ;;
            esac

            if ! in_array "$opt" ${ALLOWED_PBS_OPTS[@]+"${ALLOWED_PBS_OPTS[@]}"}; then
                reject "#PBS -$opt is not allowed (allowed: ${ALLOWED_PBS_OPTS[*]})"
                # Skip its value too (e.g. '#PBS -m abe'), so it isn't reported a second time.
                if [[ -z "$val" && "${toks[i+1]:-}" != -* ]]; then i=$((i + 1)); fi
                i=$((i + 1)); continue
            fi

            # All allowlisted options take a value.
            if [[ -z "$val" ]]; then
                i=$((i + 1)); val="${toks[i]:-}"
            fi

            case "$opt" in
                N)
                    if [[ -n "$job_name" ]]; then
                        reject "duplicate #PBS -N directive ('$val')"
                    else
                        job_name="$val"
                    fi ;;
                l)
                    parse_resource_list "$val" ;;
                J)
                    if (( has_array )); then
                        reject "duplicate #PBS -J directive ('$val')"
                    else
                        has_array=1
                        if [[ "$val" =~ ^([0-9]+)-([0-9]+)(:([0-9]+))?$ ]]; then
                            s=$((10#${BASH_REMATCH[1]}))
                            e=$((10#${BASH_REMATCH[2]}))
                            st=$((10#${BASH_REMATCH[4]:-1}))
                            if (( st > 0 && e >= s )); then
                                array_n=$(( (e - s) / st + 1 ))
                            else
                                reject "bad array range '$val'"
                            fi
                        else
                            reject "unparseable array range '$val'"
                        fi
                    fi ;;
                W)
                    check_w_directive "$val" ;;
                o|e)
                    check_output_path "-$opt" "$val" ;;
                P)
                    [[ "$val" =~ ^[A-Za-z0-9_.-]+$ ]] || reject "invalid project code in #PBS -P '$val'" ;;
                j)
                    [[ "$val" =~ ^(oe|eo|n)$ ]] || reject "invalid #PBS -j value '$val' (expected oe, eo, or n)" ;;
            esac
            i=$((i + 1))
        done
    done < "$SCRIPT"

    # -----------------------------------------------------------------------
    # Policy checks
    # -----------------------------------------------------------------------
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
        wt_fmt="$(awk -v s="$walltime_s" 'BEGIN{printf "%.2f", s/3600}' | sed 's/\.00$//; s/\(\.[0-9]\)0$/\1/')"
        reject "walltime ${wt_fmt}h exceeds limit of ${MAX_WALLTIME_HOURS}h"
    fi

    if [[ -z "$ncpus" ]]; then
        reject "missing ncpus (e.g. '#PBS -l ncpus=4')"
    elif (( ncpus > MAX_NCPUS )); then
        reject "ncpus=$ncpus exceeds limit of $MAX_NCPUS"
    fi

    if [[ -z "$mem_kb" ]]; then
        reject "missing mem (e.g. '#PBS -l mem=8G')"
    elif (( mem_kb > MAX_MEM_GB * 1024 * 1024 )); then
        mem_fmt="$(awk -v k="$mem_kb" 'BEGIN{printf "%.1f", k/1048576}' | sed 's/\.0$//')"
        reject "mem ${mem_fmt}G exceeds limit of ${MAX_MEM_GB}G"
    fi

    if (( has_array )); then
        if (( MAX_ARRAY_SUBJOBS == 0 )); then
            reject "array jobs (#PBS -J) are not allowed"
        elif (( array_n > MAX_ARRAY_SUBJOBS )); then
            reject "array of $array_n subjobs exceeds limit of $MAX_ARRAY_SUBJOBS"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Content denylist + nounset check (joins backslash continuations; zero forks)
# ---------------------------------------------------------------------------
lineno=0
logical=""
start_lineno=0
has_nounset=0
# Matches `set -u`, `set -euo pipefail`, `set -eu`, and `set -o errexit -o nounset`
# (the -u / -o nounset may appear anywhere among set's arguments).
nounset_re='(^|[;&|[:space:]])set[[:space:]]+([^;&|]*[[:space:]])?((-[A-Za-z]*u[A-Za-z]*)|(-o[[:space:]]+nounset))([[:space:];&|]|$)'
shebang_u_re='^#!.*/(env[[:space:]]+)?(ba)?sh[[:space:]]+-[A-Za-z]*u'

check_logical_line() {
    local lno="$1" text="$2" pat
    if [[ "$text" =~ $nounset_re ]]; then
        has_nounset=1
    fi
    for pat in ${ACTIVE_PATTERNS[@]+"${ACTIVE_PATTERNS[@]}"}; do
        if [[ "$text" =~ $pat ]]; then
            reject "line $lno matches denied pattern /$pat/: ${text#"${text%%[![:space:]]*}"}"
            (( ! SANDBOX )) && [[ "$pat" =~ (^|[^[:alnum:]_])(rm|unlink|shred|truncate|delete)([^[:alnum:]_]|$) ]] && delete_hint=1
        fi
    done
}

while IFS= read -r raw || [[ -n "$raw" ]]; do
    lineno=$((lineno + 1))
    raw="${raw%$'\r'}"
    if (( lineno == 1 )) && [[ "$raw" =~ $shebang_u_re ]]; then
        has_nounset=1
    fi
    if [[ -z "$logical" && "$raw" =~ ^[[:space:]]*# ]]; then
        continue
    fi
    if [[ -z "$logical" ]]; then
        start_lineno=$lineno
    fi
    if [[ "$raw" == *'\' ]]; then
        logical+="${raw%\\} "
        continue
    fi
    logical+="$raw"
    check_logical_line "$start_lineno" "$logical"
    logical=""
done < "$SCRIPT"

if [[ -n "$logical" ]]; then
    check_logical_line "$start_lineno" "$logical"
fi

if (( ! CONTENT_ONLY && REQUIRE_NOUNSET && ! has_nounset )); then
    reject "missing 'set -u' (or 'set -euo pipefail'); required to guard against unset variables"
fi

# ---------------------------------------------------------------------------
if (( ${#problems[@]} > 0 )); then
    for p in "${problems[@]}"; do echo "REJECT: $p"; done
    if (( delete_hint )); then
        echo "HINT: to delete files or folders inside your project's workdir, use"
        echo "      \$HOME/.local/share/hportalc/bin/workdir_rm PATH... (see docs/projects.md)"
    fi
    exit 1
fi

if (( CONTENT_ONLY )); then
    if (( SANDBOX )); then echo "OK: content-only checks passed (sandboxed: syntax only)"; else echo "OK: content-only checks passed"; fi
    exit 0
fi

printf 'OK: name=%s ncpus=%s mem=%sG walltime=%sh%s%s\n' \
    "$job_name" "$ncpus" \
    "$(awk -v k="$mem_kb" 'BEGIN{printf "%.1f", k/1048576}')" \
    "$(awk -v s="$walltime_s" 'BEGIN{printf "%.2f", s/3600}')" \
    "$( (( has_array )) && echo " array=$array_n" )" \
    "$( (( SANDBOX )) && echo " sandboxed" )"
exit 0
